import AppKit
import SwiftUI

// MARK: - 应用代理：菜单栏状态项 + 服务装配

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var instanceChannel: String { Bundle.main.bundleIdentifier == "local.rubick.screenshot-test" ? "rubickScreenshotTest" : "cbt" }
    private var statusItem: NSStatusItem?
    private let store = HistoryStore.shared
    private let monitor = ClipboardMonitor.shared
    private let hotkeys = HotkeyManager.shared
    private let panelController = HistoryPanelController.shared
    private let pinController = PinController.shared
    private let settingsController = SettingsController.shared
    private let screenshotController = ScreenshotController.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 外观不锁定：设计规范 §2 —— 面板类 UI 随系统亮暗双态（Theme v2 已适配），
        // 屏幕工作浮层走 nsXxx(dark: true) 恒暗。此前为旧样式兜底的 darkAqua 全局锁随 WP1 解除。
        // 调试模式：打开标注编辑器并自拍截屏到 /tmp（诊断渲染问题用）
        if CommandLine.arguments.contains("--debug-editor-shot") {
            runDebugEditorShot()
            return
        }
        // 调试：走真实 ⌘⇧A 管线弹出框选覆盖层（Computer Use 首点/跳动自查用）
        if CommandLine.arguments.contains("--debug-capture-live") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.captureScreenshot()
            }
        }
        // 调试：呈现捕获工具条并自截渲染结果到 /tmp/rubick-toolbar.png（清晰度/键帽自查）
        if CommandLine.arguments.contains("--debug-toolbar-shot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                InlineScreenshotController.shared.debugPresentToolbar()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    Self.captureScreen(to: "/tmp/rubick-toolbar.png")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                }
            }
            return
        }
        // 调试：启动即打开设置窗（对照 Stitch 稿做视觉自查用）
        if CommandLine.arguments.contains("--open-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.openSettings()
            }
        }
        // 调试：钉图裸图样式自拍 → /tmp/rubick-pin.png
        if CommandLine.arguments.contains("--debug-pin-shot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                PinController.shared.pin(image: Self.debugTestImage())
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    Self.captureScreen(to: "/tmp/rubick-pin.png")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        // 调试：弹壳 Dock 自拍 → /tmp/rubick-dock.png
        if CommandLine.arguments.contains("--debug-dock-shot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                ShellDockController.shared.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    Self.captureScreen(to: "/tmp/rubick-dock.png")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        // 调试：历史面板样式自拍 → /tmp/rubick-panel.png
        if CommandLine.arguments.contains("--debug-panel-shot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                HistoryPanelController.shared.debugHoldOpen = true
                HistoryPanelController.shared.show(fromHotkey: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    Self.captureScreen(to: "/tmp/rubick-panel.png")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        // 单实例握手：响应其他实例的探测
        DistributedNotificationCenter.default().addObserver(
            forName: .init("\(self.instanceChannel).areYouRunning"), object: nil, queue: .main
        ) { _ in
            DistributedNotificationCenter.default().postNotificationName(
                .init("\(self.instanceChannel).imRunning"), object: nil,
                userInfo: ["pid": ProcessInfo.processInfo.processIdentifier],
                deliverImmediately: true)
        }
        // 菜单栏图标隐藏后，重新从 Finder/启动台打开应用仍能进入设置
        DistributedNotificationCenter.default().addObserver(
            forName: .init("\(self.instanceChannel).showSettings"), object: nil, queue: .main
        ) { _ in
            SettingsController.shared.show()
        }

        // 单实例：重复启动时直接退出（功能清单 5.4）
        if isDuplicateInstance() {
            DistributedNotificationCenter.default().postNotificationName(
                .init("\(self.instanceChannel).showSettings"), object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }

        // 纯菜单栏应用（不占 Dock）
        NSApp.setActivationPolicy(.accessory)
        applyStoredTheme()

        setupStatusItem()
        wireServices()
        ClotheslineController.shared.start()
        if !hotkeys.isRegistered(.togglePanel) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                Toast.shared.showImportant("剪贴板快捷键「\(self.hotkeys.panelShortcutDisplay)」被占用，请在快捷键设置中更换；菜单栏仍可打开。")
            }
        }
        hotkeys.onAction = { [weak self] action in
            self?.handleHotkey(action)
        }

        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-interactions"), CommandLine.arguments.count > index + 1 {
            let path = CommandLine.arguments[index + 1]
            let state: [String: Any] = [
                "clipboardShortcut": hotkeys.panelShortcutDisplay,
                "clipboardShortcutRegistered": hotkeys.isRegistered(.togglePanel),
                "presentation": ClipboardPresentation.current.rawValue,
                "photoWallDisplays": ClotheslineController.shared.layoutDiagnostics,
                "accessibilityTrusted": AXIsProcessTrusted(),
                "menuBarOnly": NSApp.activationPolicy() == .accessory
            ]
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
        }

        if CommandLine.arguments.contains("--show-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                SettingsController.shared.show()
            }
        }

        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-menu-bar"),
           CommandLine.arguments.count > index + 1 {
            let path = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MenuBarDiagnostics.run(to: path)
            }
        }

        // 首次启动引导辅助功能权限（模拟粘贴需要）
        if !AXIsProcessTrusted() {
            requestAccessibilityIfNeeded()
        }
        if Bundle.main.bundleIdentifier == "local.rubick.screenshot-test",
           CommandLine.arguments.contains("--diagnose-screenshot-layout") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                CaptureController.shared.captureInteractive()
            }
        }
    }

    /// 从 Finder / 启动台再次打开已运行的实例时，直接露出设置窗（隐藏菜单栏图标后的兜底入口）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsController.shared.show()
        return true
    }

    /// 是否已有同应用实例在运行
    private func isDuplicateInstance() -> Bool {
        // The screenshot test build has its own identity and data, so it can coexist with the daily app.
        if Bundle.main.bundleIdentifier == "local.rubick.screenshot-test" {
            return NSWorkspace.shared.runningApplications.contains {
                $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.bundleIdentifier == Bundle.main.bundleIdentifier
            }
        }
        // 1) 分布式通知握手（可靠，不依赖进程枚举）
        let center = DistributedNotificationCenter.default()
        let myPID = ProcessInfo.processInfo.processIdentifier
        var gotReply = false
        var token: NSObjectProtocol?
        token = center.addObserver(forName: .init("\(self.instanceChannel).imRunning"), object: nil, queue: .main) { note in
            if let pid = note.userInfo?["pid"] as? Int32, pid != myPID {
                gotReply = true
            }
        }
        center.postNotificationName(.init("\(self.instanceChannel).areYouRunning"), object: nil,
                                    userInfo: ["pid": myPID], deliverImmediately: true)
        let deadline = Date().addingTimeInterval(0.35)
        while Date() < deadline && !gotReply {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if let token = token { center.removeObserver(token) }
        if gotReply { return true }

        // 2) bundleID / 可执行路径比对兜底
        let myBundleID = Bundle.main.bundleIdentifier
        let myExec = Bundle.main.executableURL?.path
        let others = NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != myPID else { return false }
            if let myBundleID = myBundleID, let bid = app.bundleIdentifier {
                return bid == myBundleID
            }
            return myExec != nil && app.executableURL?.path == myExec
        }
        return !others.isEmpty
    }

    /// 调试：生成彩色测试图 → 打开标注编辑器 → 应用自身权限截屏 → /tmp/rubick-editor.png
    private func runDebugEditorShot() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let img = Self.debugTestImage()
            AnnotationController.shared.show(image: img) { _ in }
            // 等视图 onAppear 设置 imageRect 后再注入（displaySize 需正确）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                AnnotationController.shared.debugAddSampleAnnotations()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                let screen = NSScreen.main ?? NSScreen.screens.first
                if let sid = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   let cg = CGDisplayCreateImage(CGDirectDisplayID(sid.uint32Value)) {
                    let ns = NSImage(cgImage: cg, size: screen?.frame.size ?? .zero)
                    try? ns.pngData()?.write(to: URL(fileURLWithPath: "/tmp/rubick-editor.png"))
                }
                // 展平成品的验证图
                if let flat = AnnotationController.shared.debugFlattenedImage() {
                    try? flat.pngData()?.write(to: URL(fileURLWithPath: "/tmp/rubick-flattened.png"))
                }
                NSApp.terminate(nil)
            }
        }
    }

    /// 全屏截屏存 PNG（调试自拍用）
    static func captureScreen(to path: String) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let sid = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           let cg = CGDisplayCreateImage(CGDirectDisplayID(sid.uint32Value)) {
            let ns = NSImage(cgImage: cg, size: screen?.frame.size ?? .zero)
            try? ns.pngData()?.write(to: URL(fileURLWithPath: path))
        }
    }

    static func debugTestImage() -> NSImage {
        let size = CGSize(width: 900, height: 560)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 560,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for i in 0..<12 {
            NSColor(hue: CGFloat(i) / 12.0, saturation: 0.65, brightness: 0.9, alpha: 1).setFill()
            NSRect(x: CGFloat(i % 4) * 225, y: CGFloat(i / 4) * 190, width: 225, height: 190).fill()
        }
        // 右下区域：平滑渐变 + 细字（马赛克/模糊效果验证区）
        let grad = NSGradient(colors: [NSColor.red, NSColor.blue, NSColor.yellow])!
        grad.draw(in: NSRect(x: 500, y: 30, width: 380, height: 200), angle: -45)
        let smallAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15),
            .foregroundColor: NSColor.black
        ]
        ("SECRET 12345 TOP SECRET" as NSString).draw(at: NSPoint(x: 520, y: 120), withAttributes: smallAttrs)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 42),
            .foregroundColor: NSColor.white
        ]
        ("RUBICK DEBUG IMAGE" as NSString).draw(at: NSPoint(x: 60, y: 120), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }

    // MARK: 服务装配

    private func wireServices() {
        store.limit = UserDefaults.standard.object(forKey: "historyLimit") as? Int ?? 50
        monitor.ignorePasswordManagers = UserDefaults.standard.object(forKey: "ignorePassword") as? Bool ?? true
        monitor.onText = { [weak self] text in
            self?.store.addText(text, sourceApp: self?.monitor.lastSourceBundleID)
        }
        monitor.onImageData = { [weak self] data in
            self?.store.addImageData(data, sourceApp: self?.monitor.lastSourceBundleID)
        }
        monitor.onImage = { [weak self] img in
            self?.store.addImage(img, sourceApp: self?.monitor.lastSourceBundleID)
        }
        monitor.onFiles = { [weak self] paths in
            self?.store.addFiles(paths, sourceApp: self?.monitor.lastSourceBundleID)
        }
        monitor.start()
        screenshotController.onCaptured = { [weak self] img in
            // 标注确认产物替换剪贴板（抑制监听，历史由 addImage 显式入册一次）
            copyImageToClipboardSuppressingMonitor(img)
            self?.store.addImage(img)
            ShotActionBar.shared.show(image: img)   // 截图后可选直接钉图（功能清单 3.5）
        }
    }

    private func handleHotkey(_ action: HotkeyManager.Action) {
        switch action {
        case .togglePanel:
            ClipboardPresentation.toggle(fromHotkey: true)
        case .screenshot:
            hideOverlaysForCapture()
            screenshotController.captureInteractive()
        case .dragTranslate:
            hideOverlaysForCapture()
            CaptureController.shared.captureForTranslation()
        case .pinClipboard:
            hideOverlaysForCapture()
            pinImageFromPasteboard()
        case .dragOCR:
            hideOverlaysForCapture()
            CaptureController.shared.captureForOCR()
        case .longScreenshot:
            hideOverlaysForCapture()
            CaptureController.shared.captureForLong()
        case .screenRecord:
            if RecordingController.shared.isRecording {
                RecordingController.shared.stop(keepFile: true)
            } else {
                hideOverlaysForCapture()
                CaptureController.shared.captureForRecord()
            }
        case .delayedScreenshot:
            hideOverlaysForCapture()
            CaptureController.shared.captureDelayed()
        case .openSettings:
            settingsController.toggle()
        case .pinPassThrough:
            PinController.shared.disableAllPassThrough()
        }
    }

    /// 截图/划词/取字/钉图前收起自家浮层：Dock、Toast 都是屏幕上的常驻浮窗，
    /// 全屏捕获会把它们一起拍进成图（截图自污染 / 划词把 Dock 文字识别进去）
    private func hideOverlaysForCapture() {
        panelController.close()
        ShellDockController.shared.hide()
        PinController.shared.hideManager()
        ShotActionBar.shared.hide()
        Toast.shared.hide()
    }

    /// 钉剪贴板贴图（Snipaste F3 式）：剪贴板有图则直接置顶到鼠标位置，不改动剪贴板内容
    private func pinImageFromPasteboard() {
        let pb = NSPasteboard.general
        guard let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
              let img = NSImage(data: data), img.size.width > 0 else {
            Toast.shared.showImportant("剪贴板中没有图片（先复制或截图一张）")
            return
        }
        PinController.shared.pin(image: img, at: NSEvent.mouseLocation)
        Toast.shared.show("已钉在桌面 · 双击贴图取消")
    }

    // MARK: 菜单栏

    private func setupStatusItem() {
        syncStatusItemVisibility()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.syncStatusItemVisibility()
        }
    }

    /// 设置里的主题需在重启后仍然生效，否则界面会显示“浅色”却跟着系统暗色
    private func applyStoredTheme() {
        switch UserDefaults.standard.string(forKey: "theme") ?? "system" {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }

    private var syncingStatusItem = false

    private func syncStatusItemVisibility() {
        // NSStatusItem 创建/移除会写 UserDefaults 并回发 didChange，必须防止递归重入
        guard !syncingStatusItem else { return }
        syncingStatusItem = true
        defer { syncingStatusItem = false }
        let hidden = UserDefaults.standard.bool(forKey: "menuBar.hidden")
        if hidden {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
            }
            statusItem = nil
            panelController.statusButton = nil
            return
        }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = RubickBrand.menuBarImage(size: 18)
            button.imagePosition = .imageOnly
            button.toolTip = "拉比克 · 剪贴板历史"
            button.action = #selector(statusItemClicked)
            button.target = self
        }
        statusItem = item
        panelController.statusButton = item.button   // 面板锚定菜单栏图标
    }

    @objc private func statusItemClicked() {
        guard let button = statusItem?.button else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "测试版"
        StatusMenuPanelController.shared.sections = [
            .init(zh: "捕捉", en: "CAPTURE", trailing: nil, entries: [
                .init(title: "区域截图", symbol: "camera", shortcut: "⌘⇧A", style: .normal, action: { [weak self] in self?.captureScreenshot() }),
                .init(title: "划图取字", symbol: "text.viewfinder", shortcut: "⌘⇧X", style: .normal, badge: "OCR", action: { [weak self] in self?.startDragOCR() }),
                .init(title: "延时截图", symbol: "timer", shortcut: "⌘⌥⇧G", style: .normal, action: { [weak self] in self?.captureDelayedAction() }),
                .init(title: "长截图（滚动拼接）", symbol: "photo.on.rectangle.angled", shortcut: "⌘⇧L", style: .normal, action: { [weak self] in self?.captureLongShot() }),
                .init(title: "录屏", symbol: "record.circle", shortcut: "⌘⌥R", style: .normal, action: { [weak self] in self?.captureScreenRecord() }),
            ]),
            .init(zh: "剪贴板", en: "CLIPBOARD", trailing: nil, entries: [
                .init(title: "打开主面板", symbol: "clipboard", shortcut: "⇧⌘Z", style: .featured, action: { [weak self] in self?.togglePanel() }),
                .init(title: "钉贴图", symbol: "pin", shortcut: "⌘⇧P", style: .normal, action: { [weak self] in self?.pinClipboardImage() }),
            ]),
            .init(zh: "随手夹", en: "HANGING SHELF", trailing: "已挂 \(HistoryStore.shared.items.count) 张", entries: [
                .init(title: "显示随手夹", symbol: "paperclip", shortcut: nil, style: .normal, action: { [weak self] in self?.showClothesline() }),
                .init(title: "取空自动收起", symbol: "link", shortcut: nil, style: .toggle, isOn: UserDefaults.standard.object(forKey: "clothesline.autoRetract") as? Bool ?? true, subtitle: "内容取空后自动收起", action: nil),
            ]),
            .init(zh: "管理", en: "MANAGEMENT", trailing: nil, entries: [
                .init(title: "偏好设置…", symbol: "gearshape", shortcut: "⌘,", style: .normal, action: { [weak self] in self?.openSettings() }),
                .init(title: "清空历史…", symbol: "trash", shortcut: nil, style: .destructive, action: { [weak self] in self?.clearHistory() }),
                .init(title: "退出拉比克", symbol: "power", shortcut: "⌘Q", style: .normal, action: { self.quit() }),
            ]),
        ]
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        StatusMenuPanelController.shared.footer = ("Rubick v\(version)", "macOS \(osv.majorVersion).\(osv.minorVersion)")
        StatusMenuPanelController.shared.toggle(anchor: button)
    }

    // MARK: 菜单动作

    @objc private func togglePanel() {
        ClipboardPresentation.toggle()
    }

    @objc private func captureScreenshot() {
        panelController.close()
        screenshotController.captureInteractive()
    }

    @objc private func captureLongShot() {
        panelController.close()
        // 用户裁决（2026-11-29）：默认滚轮手动拼接；自动走控制条方向按钮
        CaptureController.shared.captureForLong()
    }

    @objc private func captureScreenRecord() {
        panelController.close()
        if RecordingController.shared.isRecording {
            RecordingController.shared.stop(keepFile: true)
        } else {
            CaptureController.shared.captureForRecord()
        }
    }

    @objc private func captureDelayedAction() {
        panelController.close()
        CaptureController.shared.captureDelayed()
    }

    @objc private func showClothesline() {
        panelController.close()
        UserDefaults.standard.set("clothesline", forKey: "panel.form")
        ClipboardPresentation.apply()
        ClotheslineController.shared.presentFromMenu()
    }

    @objc private func startDragOCR() {
        panelController.close()
        CaptureController.shared.captureForOCR()
    }

    @objc private func pinClipboardImage() {
        pinImageFromPasteboard()
    }

    @objc private func clearHistory() {
        confirmClearHistory()
    }

    @objc private func openSettings() {
        settingsController.show()
    }

    @objc private func quit() {
        pinController.unpinAll()
        NSApp.terminate(nil)
    }
}
