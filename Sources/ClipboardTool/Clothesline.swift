import AppKit
import ApplicationServices

/// Persist the old values so existing installations retain their chosen style.
enum ClipboardPresentation: String, CaseIterable {
    case native = "panel", dock, clothesline
    static var current: Self { Self(rawValue: UserDefaults.standard.string(forKey: "panel.form") ?? "panel") ?? .native }
    static func apply() {
        HistoryPanelController.shared.close()
        ShellDockController.shared.hide()
        ClotheslineController.shared.refreshStyle()
    }
    static func toggle(fromHotkey: Bool = false) {
        switch current {
        case .native: ShellDockController.shared.hide(); HistoryPanelController.shared.toggle(fromHotkey: fromHotkey)
        case .dock: HistoryPanelController.shared.close(); ShellDockController.shared.toggle()
        case .clothesline: HistoryPanelController.shared.close(); ShellDockController.shared.hide(); ClotheslineController.shared.toggle(fromHotkey: fromHotkey)
        }
    }
}

struct ClotheslineLayout {
    static let trayHeight: CGFloat = 196
    static let cardHeight: CGFloat = 116
    static let cardTop: CGFloat = 58
    static let cardGap: CGFloat = 16
    static let sideMargin: CGFloat = 30

    /// 随手夹托盘：始终铺满屏幕可见宽度，贴屏幕上缘；高度固定，不随屏幕高度增长。
    static func frame(screen: CGRect, visible: CGRect, expanded: Bool, cutout: CGRect? = nil) -> CGRect {
        let height = min(trayHeight, visible.height - 8)
        let top = visible.maxY - 4
        return CGRect(x: visible.minX, y: max(visible.minY, top - height),
                      width: visible.width, height: height)
    }

    /// 卡片宽度随托盘宽度伸缩，高度固定——大屏多放几张，小屏自动收窄卡片。
    static func cardSize(for boundsWidth: CGFloat) -> CGSize {
        let width = min(224, max(168, (boundsWidth / 7.2).rounded()))
        return CGSize(width: width, height: cardHeight)
    }
    /// 诊断与外接屏验证用；布局本身不再避让刘海。
    static func cutout(on screen: NSScreen) -> CGRect? {
        guard screen.safeAreaInsets.top > 0 else { return nil }
        let left = screen.auxiliaryTopLeftArea, right = screen.auxiliaryTopRightArea
        let start = left?.maxX ?? (screen.frame.midX - 100)
        let end = right?.minX ?? (screen.frame.midX + 100)
        return CGRect(x: start, y: screen.frame.maxY - screen.safeAreaInsets.top,
                      width: max(1, end - start), height: screen.safeAreaInsets.top)
    }
    static func cardSize(image: CGSize?, text: String?) -> CGSize {
        if let image, image.width > 0, image.height > 0 {
            let ratio = image.width / image.height
            let height = min(150, max(72, 120 / sqrt(ratio)))
            let width = min(210, max(80, height * ratio))
            return CGSize(width: width + 18, height: height + 50)
        }
        let value = String((text ?? "").prefix(600))
        let width: CGFloat = value.count < 35 ? 132 : (value.count < 120 ? 168 : 200)
        let measured = (value as NSString).boundingRect(with: CGSize(width: width - 20, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 13)])
        return CGSize(width: width, height: min(160, max(64, ceil(measured.height) + 32)) + 50)
    }
    /// 连续挂绳：内容总宽（卡片 + 间距 + 两端留白）。
    static func railWidth(widths: [CGFloat], gap: CGFloat = cardGap, margin: CGFloat = sideMargin) -> CGFloat {
        guard !widths.isEmpty else { return 0 }
        return margin + widths.reduce(0, +) + gap * CGFloat(widths.count - 1) + margin
    }
    /// 卡片水平排列：放得下时居中，放不下时可横向滚动；所有卡片顶部对齐，不随宽度变高。
    static func railFrames(sizes: [CGSize], offset: CGFloat, boundsWidth: CGFloat,
                           gap: CGFloat = cardGap, margin: CGFloat = sideMargin) -> [CGRect] {
        let content = railWidth(widths: sizes.map(\.width), gap: gap, margin: margin)
        let maxOffset = max(0, content - boundsWidth)
        let clamped = min(max(0, offset), maxOffset)
        let total = sizes.reduce(0) { $0 + $1.width } + gap * CGFloat(max(0, sizes.count - 1))
        let fits = content <= boundsWidth
        var x = fits ? (boundsWidth - total) / 2 : margin - clamped
        var frames: [CGRect] = []
        for size in sizes {
            frames.append(CGRect(x: x, y: cardTop, width: size.width, height: size.height))
            x += size.width + gap
        }
        return frames
    }
    /// 接取区位置：覆盖刘海本体及其下方缓冲（无刘海屏为顶部居中窄条）。
    /// 用户瞄准"刘海"甩文件即可命中；宽度略大于刘海，左右稍偏也接得住。
    static func catcherFrame(screen: CGRect, visible: CGRect, cutout: CGRect?) -> CGRect {
        let width: CGFloat = 560
        let safeTop = screen.maxY - visible.maxY
        let height: CGFloat = cutout != nil ? safeTop + 96 : 96
        let center = cutout?.midX ?? screen.midX
        let x = min(max(center - width / 2, visible.minX), visible.maxX - width)
        return CGRect(x: x, y: screen.maxY - height, width: width, height: height)
    }
    static func items(_ items: [ClipboardItem]) -> [ClipboardItem] { items }
    static func isEditable(role: String?, valueSettable: Bool, explicitlyEditable: Bool) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role ?? "") || valueSettable || explicitlyEditable
    }
}

final class ClotheslinePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 隐形拖拽接取区：常驻刘海带，平时对点击穿透（hitTest 返回 nil）；
/// 检测到拖拽会话时变为实体并可接收文件，同时画出虚线引导框指引用户投放。
final class ClotheslineDragCatcher: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ClotheslineDragCatcherView: NSView {
    weak var controller: ClotheslineController?
    var isRopeVisible: (() -> Bool)?
    /// 拖拽会话进行中（由控制器的全局鼠标监听翻转）；此静态标记必须走主线程。
    static var dragSessionActive = false
    private var pulseTimer: Timer?
    private var dashPhase: CGFloat = 0
    /// 拖拽中的文件名（draggingEntered 抓取，用于「松手挂上 "文件名"」提示）
    var pendingFilenames: [String] = []
    deinit { pulseTimer?.invalidate() }

    /// 引导框呼吸动画：仅拖拽会话进行时运转，会话结束自动停表
    private func ensurePulse() {
        guard pulseTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.receptive {
                self.dashPhase += 0.7
                self.needsDisplay = true
            } else {
                timer.invalidate(); self.pulseTimer = nil
            }
        }
        pulseTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        (Self.dragSessionActive && !(isRopeVisible?() ?? false)) ? self : nil
    }
    override func draw(_ dirtyRect: NSRect) {
        guard Self.dragSessionActive, !(isRopeVisible?() ?? false) else { return }
        ensurePulse()
        let pill = bounds.insetBy(dx: 10, dy: 6)
        let path = NSBezierPath(roundedRect: pill, xRadius: 13, yRadius: 13)
        NSColor(calibratedWhite: 0.05, alpha: 0.88).setFill(); path.fill()
        // 呼吸辉光：外圈柔光随相位起伏（稿 drop-pulse 2s 呼吸）
        let breathe = 0.5 + 0.5 * sin(dashPhase * 0.18)
        RubickTheme.nsAccent(dark: true, alpha: 0.08 + 0.10 * CGFloat(breathe)).setStroke()
        let glow = NSBezierPath(roundedRect: pill.insetBy(dx: -2.5, dy: -2.5), xRadius: 15, yRadius: 15)
        glow.lineWidth = 5; glow.stroke()
        // 蚂蚁线：虚线相位行进
        let dash = NSBezierPath(roundedRect: pill.insetBy(dx: 1.5, dy: 1.5), xRadius: 12, yRadius: 12)
        RubickTheme.nsAccent(dark: true, alpha: 0.9).setStroke()
        dash.lineWidth = 1.2; dash.setLineDash([4, 3], count: 2, phase: dashPhase); dash.stroke()
        // 左：翡翠图标块（稿 console 的 file_download 徽块）
        let box = CGRect(x: pill.minX + 20, y: pill.midY - 15, width: 30, height: 30)
        RubickTheme.nsAccent(dark: true, alpha: 0.16).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        RubickTheme.nsAccent(dark: true, alpha: 0.4).setStroke()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).lineWidth = 1; NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).stroke()
        if let icon = NSImage(systemSymbolName: "arrow.down.to.line", accessibilityDescription: "投放")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
            let tinted = NSImage(size: icon.size, flipped: false) { rect in
                icon.draw(in: rect)
                RubickTheme.nsAccent(dark: true, alpha: 1).set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let ratio = min(16 / icon.size.width, 16 / icon.size.height)
            tinted.draw(in: CGRect(x: box.midX - icon.size.width * ratio / 2, y: box.midY - icon.size.height * ratio / 2,
                                   width: icon.size.width * ratio, height: icon.size.height * ratio))
        }
        // 右：标题 + 文件名行（稿 Release to hang "文件名"）
        let title = "投放区已就绪" as NSString
        title.draw(at: CGPoint(x: box.maxX + 12, y: pill.midY - 14), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1)
        ])
        let mono: String
        if pendingFilenames.count == 1 {
            mono = "松手挂上 \"\(pendingFilenames[0])\""
        } else if pendingFilenames.count > 1 {
            mono = "松手挂上 \(pendingFilenames.count) 个文件"
        } else {
            mono = "松手把文件挂到绳上"
        }
        (mono as NSString).draw(at: CGPoint(x: box.maxX + 12, y: pill.midY + 3), withAttributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: RubickTheme.nsAccentBright(dark: true, alpha: 0.95)
        ])
    }
    private var receptive: Bool { Self.dragSessionActive && !(isRopeVisible?() ?? false) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard receptive, !(sender.draggingSource is ClotheslineView), !FileTransfer.files(from: sender.draggingPasteboard).isEmpty else { return [] }
        // 拖拽中只亮引导框，不弹绳：松手后绳子才带着新文件出现
        let names = FileTransfer.files(from: sender.draggingPasteboard).map { $0.lastPathComponent }
        pendingFilenames = Array(names.prefix(3))
        needsDisplay = true
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { receptive ? .copy : [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = FileTransfer.files(from: sender.draggingPasteboard)
        // 不再检查 receptive：mouseUp 解除武装可能先于 drop 到达（竞态会导致投放被拒），
        // 有文件就收——引导框的显隐只影响视觉。
        guard !urls.isEmpty else { return false }
        Self.dragSessionActive = false
        needsDisplay = true
        controller?.stageFilesAtMouse(urls)
        return true
    }
}

/// A non-key window preserves the actual target's first responder; no stale application bookmark is used.
final class ClotheslineController {
    static let shared = ClotheslineController()
    private var entries: [(screen: NSScreen, panel: ClotheslinePanel, view: ClotheslineView)] = []
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var suspended = false
    private var hidden = false
    /// 文件拖拽时自动打开托盘；若拖拽结束仍未投递，自动收回
    private var autoOpenedForDrag = false
    private var dragDropAccepted = false
    private var eventMonitors: [Any] = []
    private init() {}

    func start() {
        guard timer == nil else { return }
        observers.append(NotificationCenter.default.addObserver(forName: .clipboardHistoryChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.entries.forEach { $0.view.reload() }
            // 复制/截图不自动弹出；文件拖拽和剪贴板快捷键可唤起托盘。
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.refreshStyle() })
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in self?.handleDismissal(event) }) { eventMonitors.append(monitor) }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp], handler: { [weak self] event in self?.noteDragSession(event.type == .leftMouseDragged) }) { eventMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            self?.handleDismissal(event); return event
        }) { eventMonitors.append(monitor) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.008
        refreshStyle()
    }
    var layoutDiagnostics: [[String: Any]] {
        entries.map { entry in
            return ["display": (entry.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0,
                    "hasCutout": ClotheslineLayout.cutout(on: entry.screen) != nil,
                    "screenFrame": NSStringFromRect(entry.screen.frame),
                    "entryFrame": NSStringFromRect(entry.panel.frame),
                    "expanded": entry.view.expanded]
        }
    }
    func refreshStyle() {
        let migrated = entries.map { ($0.screen, $0.view.exportPresentationState()) }
        entries.forEach { $0.panel.orderOut(nil) }; entries.removeAll()
        guard ClipboardPresentation.current == .clothesline else { return }
        for screen in NSScreen.screens {
            let frame = ClotheslineLayout.frame(screen: screen.frame, visible: screen.visibleFrame, expanded: false)
            let panel = ClotheslinePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.level = .floating; panel.hidesOnDeactivate = false; panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let view = ClotheslineView(frame: CGRect(origin: .zero, size: frame.size))
            view.controller = self
            // 热插拔显示器/改分辨率时迁移垂绳与钉图状态，不让绳子凭空消失。
            if let old = migrated.first(where: { $0.0 === screen })?.1 { view.importPresentationState(old) }
            panel.contentView = view
            panel.isReleasedWhenClosed = false
            entries.append((screen, panel, view))
            if view.expanded { panel.orderFrontRegardless() }
        }
    }
    /// 拖拽会话开始/结束时翻转接取区的实体态，并让引导框同步显隐。
    /// 配合拖拽剪贴板检查，只有文件拖拽才点亮，窗口移动/文字拖拽不干扰。
    private var lastDragChangeCount = 0
    /// 拖拽会话布防：仅当拖拽剪贴板出现"新的 fileURL 会话"才武装接取区。
    /// 拖拽剪贴板会残留上一次的内容——没有 changeCount 门闩时，移动窗口的
    /// 鼠标拖动也会被误判为新文件拖拽（用户实测"移动应用就触发"的真凶）。
    func noteDragSession(_ began: Bool) {
        guard ClipboardPresentation.current == .clothesline, !suspended else { return }
        let dragPB = NSPasteboard(name: NSPasteboard.Name("Apple CFPasteboard drag"))
        if began {
            guard dragPB.changeCount != lastDragChangeCount,
                  dragPB.types?.contains(.fileURL) == true else { return }
            lastDragChangeCount = dragPB.changeCount
            ClotheslineDragCatcherView.dragSessionActive = true
            let alreadyOpen = entries.contains { $0.view.expanded }
            if !alreadyOpen {
                autoOpenedForDrag = true
                dragDropAccepted = false
                presentAtMouse(reason: "file-drag")
            }
        } else {
            guard ClotheslineDragCatcherView.dragSessionActive else { return }
            ClotheslineDragCatcherView.dragSessionActive = false
            if autoOpenedForDrag && !dragDropAccepted {
                hide()
            }
            autoOpenedForDrag = false
            dragDropAccepted = false
        }
    }
    /// 托盘接住文件后保留显示；拖拽结束检查时用于区分“真的放下了”和“路过取消”
    func noteDropAccepted() {
        dragDropAccepted = true
    }
    /// 接取区兜底接收：光标停在接取区内松手时，走与绳面拖入一致的挂入路径。
    func stageFilesAtMouse(_ urls: [URL]) {
        let entry = entries.first { $0.screen.frame.contains(NSEvent.mouseLocation) } ?? entries.first
        guard let entry else { return }
        entry.view.receiveExternalFiles(urls)
    }
    func suspendForCapture() {
        suspended = true
        entries.forEach { $0.panel.orderOut(nil) }
    }
    func resumeAfterCapture() {
        suspended = false
        guard ClipboardPresentation.current == .clothesline, !hidden else { return }
        entries.forEach { if $0.view.expanded, $0.view.interaction.isOpen { $0.panel.orderFrontRegardless() } }
        FileTrace.log("resumeAfterCapture: 恢复 \(entries.filter { $0.view.expanded }.count) 个屏的绳")
    }
    func toggle(fromHotkey: Bool = false) {
        if entries.isEmpty { refreshStyle() }
        guard !suspended else { Toast.shared.showImportant("请先完成或取消截图，再打开随手夹"); return }
        let entry = entries.first { $0.screen.frame.contains(NSEvent.mouseLocation) } ?? entries.first
        guard let entry, !entry.view.dragging, !entry.view.receivingFiles else { return }
        if entry.view.expanded {
            hide()
        } else {
            hidden = false
            for other in entries where other.view !== entry.view && other.view.expanded {
                setExpanded(false, view: other.view)
            }
            setExpanded(true, view: entry.view, feedback: true)
        }
    }
    func presentAtMouse(reason: String) {
        FileTrace.log("presentAtMouse reason=\(reason)")
        if entries.isEmpty { refreshStyle() }
        guard ClipboardPresentation.current == .clothesline, !suspended else {
            FileTrace.log("present blocked: form/\(suspended ? "suspended" : "ok")")
            return
        }
        let entry = entries.first { $0.screen.frame.contains(NSEvent.mouseLocation) } ?? entries.first
        guard let entry, !entry.view.dragging, !entry.view.receivingFiles else { return }
        hidden = false
        setExpanded(true, view: entry.view, feedback: true)
    }

    /// 菜单「显示晾衣架」：强制切到随手夹形态并垂绳
    func presentFromMenu() {
        UserDefaults.standard.set("clothesline", forKey: "panel.form")
        ClipboardPresentation.apply()
        hidden = false
        presentAtMouse(reason: "menu")
    }
    func hide() {
        hidden = true
        entries.forEach { entry in
            if entry.view.expanded { setExpanded(false, view: entry.view) }
        }
    }
    func setExpanded(_ expanded: Bool, view: ClotheslineView, feedback: Bool = false, manual: Bool = true) {
        guard let entry = entries.first(where: { $0.view === view }), !view.dragging else { return }
        if manual { view.interaction.showManually(expanded) }
        if expanded {
            for other in entries where other.view !== view && other.view.expanded && !other.view.dragging {
                setExpanded(false, view: other.view)
            }
        }
        let wasExpanded = view.expanded
        if feedback && wasExpanded != expanded { InteractionHaptics.perform(expanded ? .alignment : .levelChange) }
        view.expanded = expanded
        let frame = ClotheslineLayout.frame(screen: entry.screen.frame, visible: entry.screen.visibleFrame, expanded: expanded)
        // 只在真实过渡时播垂下/收绳动画；绳已垂下时补挂新内容不得整面闪断。
        if expanded != wasExpanded {
            view.reveal(expanded, frame: frame)   // 动画内负责 setFrame / orderFront / orderOut
        } else if expanded {
            entry.panel.setFrame(frame, display: true)
            entry.panel.orderFrontRegardless()
        } else {
            entry.panel.orderOut(nil)
        }
        view.frame = CGRect(origin: .zero, size: frame.size); view.needsDisplay = true
    }
    private func handleDismissal(_ event: NSEvent) {
        guard !suspended, !hidden else { return }
        let escape = event.type == .keyDown && event.keyCode == 53
        guard escape || event.type == .leftMouseDown || event.type == .rightMouseDown else { return }
        for entry in entries where entry.view.expanded {
            let view = entry.view
            guard !view.dragging, !view.receivingFiles, !view.menuOpen else { continue }
            // 面板内的右键是呼出上下文菜单，不算收起。
            if event.type == .rightMouseDown, entry.panel.frame.contains(NSEvent.mouseLocation) { continue }
            let local = view.convert(entry.panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if escape || !entry.panel.frame.contains(NSEvent.mouseLocation) || !view.isInteractive(local) {
                setExpanded(false, view: view)
            }
        }
    }
    private func tick() {
        guard !suspended, ClipboardPresentation.current == .clothesline else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for entry in entries {
            let view = entry.view
            if view.dragging || view.menuOpen { continue }
            view.interaction.advance(to: now)
            if view.interaction.isOpen != view.expanded {
                setExpanded(view.interaction.isOpen, view: view, manual: false)
            }
            guard view.expanded, entry.panel.isVisible else { continue }
            let local = view.convert(entry.panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            view.updateHover(at: local)
            entry.panel.ignoresMouseEvents = !ClotheslineDragCatcherView.dragSessionActive
                && !view.receivingFiles && !view.isInteractive(local)
        }
    }
    func use(_ item: ClipboardItem, from view: ClotheslineView, copyOnly: Bool = false, fileSelection: [ClipboardItem] = []) {
        let target = NSWorkspace.shared.frontmostApplication
        let focused = Self.editableFocus(in: target)
        switch item.kind {
        case .text: writeTextToPasteboard(item.text ?? "")
        case .image:
            guard let image = HistoryStore.shared.imageFor(item) else { Toast.shared.showImportant("图片已失效"); return }
            writeImageToPasteboard(image)
        case .file:
            guard let urls = FileTransfer.urls(for: fileSelection.isEmpty ? [item] : fileSelection) else { Toast.shared.showImportant("源文件已移动或删除，请重新拖入"); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
        }
        ClipboardMonitor.shared.acknowledgeCurrentWrite()
        let automatic = UserDefaults.standard.object(forKey: "pasteAuto") as? Bool ?? true
        guard !copyOnly, automatic, let target, let focused else {
            Toast.shared.show(AXIsProcessTrusted() ? "已复制 · 在输入框中按 ⌘V" : "已复制 · 开启辅助功能权限后可单击粘贴")
            return
        }
        let version = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak view] in
            guard NSPasteboard.general.changeCount == version,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
                  let current = Self.editableFocus(in: target), CFEqual(focused, current) else {
                Toast.shared.showImportant("已复制 · 输入位置已变化，请手动粘贴"); return
            }
            simulatePaste()
            if let view { view.completeTaking(accepted: true) }
            // A key event cannot prove that another app accepted the payload.
            Toast.shared.show("已发送粘贴指令")
        }
    }
    private static func editableFocus(in app: NSRunningApplication?) -> AXUIElement? {
        guard AXIsProcessTrusted(), let app, !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute as CFString, &result) == .success,
              let result, CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = result as! AXUIElement
        var role: CFTypeRef?, editable: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editable)
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        guard ClotheslineLayout.isEditable(role: role as? String, valueSettable: settable.boolValue, explicitlyEditable: (editable as? Bool) == true) else { return nil }
        return element
    }
}

final class ClotheslineView: NSView, NSDraggingSource {
    weak var controller: ClotheslineController?
    var expanded = false
    var dragging = false
    private var items: [ClipboardItem] = []
    private var cardSizes: [CGSize] = []
    private var frames: [CGRect] = []
    private var contentWidth: CGFloat = 0
    private var scrollOffset: CGFloat = 0
    private var maxOffset: CGFloat = 0
    private var lastScroll = Date.distantPast
    private let store: HistoryStore
    private var pressed: ClipboardItem?
    private var downPoint = CGPoint.zero
    private var beganDrag = false
    private var panStart: CGPoint?
    private var panOffset: CGFloat = 0
    private var pins: [String: NSPanel] = [:]
    private var selectedFiles = Set<String>()
    var interaction = PhotoWallInteraction()
    var receivingFiles: Bool { interaction.incoming }
    private var receiptCount = 0
    private var hoveredID: String?
    private var hoverClipID: String?
    private var hoverTracking: NSTrackingArea?
    private var undoDeletion: (() -> Void)?
    private var undoTimer: Timer?
    private var revealTimer: Timer?
    private var revealAlpha: CGFloat = 1
    /// 收绳动画进行中（面板仍需绘制，draw 不能因 expanded=false 直接返回）
    private var isRetracting = false
    private var hoverTimer: Timer?
    private var shade: [String: CGFloat] = [:]
    private var outlineAlpha: [String: CGFloat] = [:]
    private var wind: [String: CGFloat] = [:]
    private var tilt: [String: CGFloat] = [:]
    private var swayPhase: [String: Double] = [:]
    private var counterText = ""
    private var counterAlpha: CGFloat = 0
    private var counterTimer: Timer?
    private var swayFrame = 0

    deinit { hoverTimer?.invalidate(); undoTimer?.invalidate(); revealTimer?.invalidate(); counterTimer?.invalidate() }

    func completeTaking(accepted: Bool) {
        receiptCount = 0
        interaction.finishTaking(accepted: accepted, at: ProcessInfo.processInfo.systemUptime)
        needsDisplay = true
    }
    /// 绳子垂下/收起：整窗从屏幕上缘滑入（轻回弹，像绳落到位置后坠一下）或上滑淡出，
    /// 替代旧的整面淡入淡出。动画内负责 setFrame / orderFront / orderOut。
    func reveal(_ expanded: Bool, frame: CGRect) {
        revealTimer?.invalidate(); revealTimer = nil
        guard let panel = window as? NSPanel else {
            isRetracting = false; revealAlpha = 1
            if expanded { window?.setFrame(frame, display: true); window?.orderFrontRegardless() }
            else { window?.orderOut(nil) }
            needsDisplay = true
            return
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            isRetracting = false; revealAlpha = 1
            if expanded { panel.setFrame(frame, display: true); panel.orderFrontRegardless() }
            else { panel.orderOut(nil) }
            needsDisplay = true
            return
        }
        let raised = CGRect(x: frame.minX, y: frame.maxY, width: frame.width, height: frame.height)
        if expanded {
            isRetracting = false; revealAlpha = 1
            panel.setFrame(raised, display: false)
            panel.orderFrontRegardless()
            let began = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.45)
                let k = Self.easeOutBack(t)
                panel.setFrame(CGRect(x: frame.minX, y: raised.minY + (frame.minY - raised.minY) * CGFloat(k),
                                      width: frame.width, height: frame.height), display: false)
                if t >= 1 { timer.invalidate(); self.revealTimer = nil }
                self.needsDisplay = true
            }
            revealTimer = timer; RunLoop.main.add(timer, forMode: .common)
        } else {
            isRetracting = true
            let from = panel.frame
            let began = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.26)
                let k = t * t
                panel.setFrame(CGRect(x: from.minX, y: from.minY + (raised.minY - from.minY) * CGFloat(k),
                                      width: from.width, height: from.height), display: false)
                self.revealAlpha = max(0, 1 - t * 1.5)
                self.needsDisplay = true
                if t >= 1 {
                    timer.invalidate(); self.revealTimer = nil
                    self.isRetracting = false; self.revealAlpha = 1
                    panel.orderOut(nil)
                }
            }
            revealTimer = timer; RunLoop.main.add(timer, forMode: .common)
        }
        needsDisplay = true
    }
    /// easeOutBack（c1=0.9，峰值约 3% 过冲：绳坠到位后轻弹回）
    private static func easeOutBack(_ t: Double) -> Double {
        let c1 = 0.9, c3 = c1 + 1
        return 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2)
    }
    private func animateHover() {
        hoverTimer?.invalidate()
        let ids = items.map(\.id)
        let fromShade = shade, fromOutline = outlineAlpha
        let target = hoveredID
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.16
        let began = ProcessInfo.processInfo.systemUptime
        let update: (Double) -> Void = { [weak self] now in
            guard let self else { return }
            let t = duration == 0 ? 1 : min(1, (now - began) / duration)
            let eased = CGFloat(t * t * (3 - 2 * t))
            for id in ids {
                let dim: CGFloat = target != nil && target != id ? 0.30 : 0
                let border: CGFloat = target == id ? 1 : 0
                self.shade[id] = (fromShade[id] ?? 0) + (dim - (fromShade[id] ?? 0)) * eased
                self.outlineAlpha[id] = (fromOutline[id] ?? 0) + (border - (fromOutline[id] ?? 0)) * eased
            }
            self.needsDisplay = true
            if t >= 1 { self.hoverTimer?.invalidate(); self.hoverTimer = nil }
        }
        if duration == 0 { update(began); return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in update(ProcessInfo.processInfo.systemUptime) }
        hoverTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area); hoverTracking = area
    }
    func updateHover(at point: CGPoint) {
        guard !dragging else { return }
        let hint: String
        if undoDeletion != nil && undoRect.contains(point) { hint = "撤销刚才的移除操作" }
        else if items.indices.contains(where: { clipRect($0).contains(point) }) { hint = "移除此记录 · 5 秒内可撤销" }
        else if items.indices.contains(where: { items[$0].kind == .image && pinRect($0).contains(point) }) {
            hint = items.indices.contains(where: { items[$0].kind == .image && pinRect($0).contains(point) && pins[items[$0].id]?.isVisible == true })
                ? "收回贴图" : "钉在桌面"
        }
        else if items.indices.contains(where: { items[$0].kind == .file && cardRect($0).contains(point) }) { hint = "拖入其他应用使用 · ⌘点击多选文件" }
        else if items.indices.contains(where: { cardRect($0).contains(point) }) { hint = "单击粘贴 · 拖入使用 · ⌥点击仅复制 · Esc 收起" }
        else { hint = "Esc 收起" }
        if toolTip != hint { toolTip = hint }
        let clip = items.indices.contains(where: { clipRect($0).contains(point) })
            ? items.enumerated().first(where: { clipRect($0.offset).contains(point) })?.element.id : nil
        if clip != hoverClipID { hoverClipID = clip; needsDisplay = true }
        let id = items.enumerated().first(where: {
            cardRect($0.offset).contains(point) || clipRect($0.offset).contains(point) || pinRect($0.offset).contains(point)
        })?.element.id
        guard id != hoveredID else { return }
        hoveredID = id; animateHover()
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        NSCursor.arrow.set()
        updateHover(at: point)
    }
    override func mouseExited(with event: NSEvent) { updateHover(at: CGPoint(x: -1, y: -1)) }
    /// 卡片强调绿（已收编 RubickTheme 恒暗浮层主色，WP5）
    private let green = RubickTheme.nsAccent(dark: true)
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    init(frame: NSRect, store: HistoryStore = .shared) { self.store = store; super.init(frame: frame); registerForDraggedTypes([.fileURL]); reload() }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    var capacity: Int { items.count }
    /// 换屏/重建 entries 时迁移垂绳与钉图状态，绳子不能凭空消失。
    struct PresentationState { var expanded: Bool; var pins: [String: NSPanel]; var scrollOffset: CGFloat }
    func exportPresentationState() -> PresentationState {
        PresentationState(expanded: expanded, pins: pins, scrollOffset: scrollOffset)
    }
    func importPresentationState(_ state: PresentationState) {
        expanded = state.expanded
        pins = state.pins
        scrollOffset = state.scrollOffset
        reflow()
    }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); reflow() }
    private func reflow() {
        let size = ClotheslineLayout.cardSize(for: bounds.width)
        cardSizes = Array(repeating: size, count: items.count)
        contentWidth = ClotheslineLayout.railWidth(widths: cardSizes.map(\.width))
        maxOffset = max(0, contentWidth - bounds.width)
        scrollOffset = min(max(0, scrollOffset), maxOffset)
        frames = ClotheslineLayout.railFrames(sizes: cardSizes, offset: scrollOffset, boundsWidth: bounds.width)
        needsDisplay = true
    }
    func reload() {
        guard !dragging else { return }
        let updated = ClotheslineLayout.items(store.items)
        items = updated
        selectedFiles.formIntersection(Set(items.filter { $0.kind == .file }.map(\.id)))
        hoveredID = nil
        hoverTimer?.invalidate(); hoverTimer = nil; shade.removeAll(); outlineAlpha.removeAll()
        let known = Set(items.map(\.id))
        wind = wind.filter { known.contains($0.key) }
        for item in items where !tilt.keys.contains(item.id) {
            let h = abs(item.id.hashValue)
            let amp = UserDefaults.standard.object(forKey: "clothesline.tilt") as? Double ?? 3
            tilt[item.id] = CGFloat(h % 60) / 10 * (amp / 3)
            swayPhase[item.id] = Double(h % 628) / 100
        }
        tilt = tilt.filter { known.contains($0.key) }
        swayPhase = swayPhase.filter { known.contains($0.key) }
        // 取空自动收绳（可在设置关闭）：历史清空时绳子立刻收走。
        if items.isEmpty, expanded, !dragging,
           UserDefaults.standard.object(forKey: "clothesline.autoRetract") as? Bool ?? true {
            interaction.showManually(false)
            controller?.setExpanded(false, view: self, manual: false)
        }
        reflow()
        pins = pins.filter { $0.value.isVisible }
        needsDisplay = true
    }
    private func cardRect(_ i: Int) -> CGRect { frames[i] }
    private func clipRect(_ i: Int) -> CGRect {
        let r = cardRect(i)
        return CGRect(x: r.maxX - 30, y: r.minY + 7, width: 23, height: 23)
    }
    private func pinRect(_ i: Int) -> CGRect {
        let card = cardRect(i)
        return CGRect(x: card.minX + 7, y: card.minY + 7, width: 23, height: 23)
    }
    private var undoRect: CGRect { CGRect(x: bounds.width - 56, y: 14, width: 30, height: 30) }
    private(set) var menuOpen = false
    func isInteractive(_ point: CGPoint) -> Bool {
        // 只有卡片与卡片上的操作按钮可点；空白区保持穿透，避免横向全宽托盘吞掉下层窗口点击。
        !expanded || (undoDeletion != nil && undoRect.contains(point)) ||
        items.indices.contains {
            cardRect($0).insetBy(dx: -12, dy: -12).contains(point)
                || clipRect($0).contains(point)
                || (items[$0].kind == .image && pinRect($0).contains(point))
        }
    }
    private func setScrollOffset(_ value: CGFloat) {
        scrollOffset = min(max(0, value), maxOffset)
        reflow()
    }
    private func pokeCounter() {
        let visible = items.enumerated().filter { frames[$0.offset].maxX > 0 && frames[$0.offset].minX < bounds.width }.map(\.offset)
        if let first = visible.first, let last = visible.last {
            counterText = first == last ? "\(first + 1) / \(items.count)" : "\(first + 1)–\(last + 1) / \(items.count)"
        } else {
            counterText = items.isEmpty ? "暂无记录" : "0 / \(items.count)"
        }
        counterAlpha = 1
        counterTimer?.invalidate()
        let began = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            if elapsed < 0.9 { return }
            self.counterAlpha = max(0, 1 - CGFloat((elapsed - 0.9) / 0.25))
            self.needsDisplay = true
            if self.counterAlpha <= 0 { timer.invalidate(); self.counterTimer = nil }
        }
        counterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        needsDisplay = true
    }
    /// 光标扫过绳面的摆动物理：接近即让位，离开后弹回，另有极轻微的悬挂晃动。
    /// 光标落在卡片上时该卡摆正，保证绘制与轴对齐命中矩形一致。
    func advanceSway(at point: CGPoint, now: TimeInterval) {
        guard !dragging, !items.isEmpty else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var changed = false
        for (i, item) in items.enumerated() {
            let frame = frames[i]
            if frame.minX > bounds.width + 260 || frame.maxX < -260 { continue }
            if reduceMotion {
                if wind[item.id] != 0 { wind[item.id] = 0; changed = true }
                continue
            }
            let dx = frame.midX - point.x
            let inf = max(0, 1 - abs(dx) / 240)
            let hover = frame.contains(point) || clipRect(i).contains(point)
            let target = hover ? 0 : (dx >= 0 ? 1 : -1) * inf * inf * 5.5
            let current = wind[item.id] ?? 0
            let next = current + (target - current) * 0.2
            if abs(next) > 3, abs(current) <= 3 { InteractionHaptics.perform() }
            if abs(next - current) > 0.015 { changed = true }
            wind[item.id] = next
        }
        // 常态下环境微晃每帧都不同；只在有摆动变化或每 4 帧刷新一次，降功耗。
        swayFrame += 1
        needsDisplay = changed || (!reduceMotion && swayFrame % 4 == 0)
    }
    private func swayAngle(for item: ClipboardItem, now: TimeInterval) -> CGFloat {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let ambient = reduceMotion ? 0 : CGFloat(sin(now * 0.9 + (swayPhase[item.id] ?? 0)) * 0.5)
        return (wind[item.id] ?? 0) + (tilt[item.id] ?? 0) + ambient
    }
    @objc private func showUsage() { Toast.shared.showImportant("卡片：单击粘贴，拖出使用，悬停右上角移除。右键有更多操作；Esc 或点外部收起。") }
    @objc private func openSettingsFromMenu() { controller?.setExpanded(false, view: self); SettingsController.shared.show() }
    @objc private func openHistoryFromMenu() { HistoryPanelController.shared.show(fromHotkey: true) }
    @objc private func collapseFromMenu() { controller?.setExpanded(false, view: self) }
    private func label(_ text: String, in rect: CGRect, size: CGFloat = 12, color: NSColor = .labelColor, bold: Bool = false, wrap: Bool = false) {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: bold ? .medium : .regular), .foregroundColor: color, .paragraphStyle: paragraph])
    }
    private static let captionTimeFormatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"; return formatter
    }()
    private static func captionTime(_ date: Date?) -> String {
        guard let date else { return "" }
        return captionTimeFormatter.string(from: date)
    }

    /// 丝线（WP11.2 方案 A）：1.5pt 主色渐变 hairline，两端 22% 渐隐 + glow；两端 7pt 光点。
    private func drawSilkRope(fromX: CGFloat, toX: CGFloat) {
        let p0 = CGPoint(x: fromX, y: 44)
        let p1 = CGPoint(x: fromX + (toX - fromX) * 0.35, y: 60)
        let p2 = CGPoint(x: fromX + (toX - fromX) * 0.65, y: 60)
        let p3 = CGPoint(x: toX, y: 44)
        let path = NSBezierPath()
        path.move(to: p0)
        path.curve(to: p3, controlPoint1: p1, controlPoint2: p2)
        // 底光 glow
        NSGraphicsContext.saveGraphicsState()
        let glow = NSBezierPath()
        glow.move(to: p0)
        glow.curve(to: p3, controlPoint1: p1, controlPoint2: p2)
        glow.lineWidth = 5
        RubickTheme.nsAccent(dark: true, alpha: 0.18).setStroke()
        glow.stroke()
        NSGraphicsContext.restoreGraphicsState()
        // 主线：1.5pt 渐变 hairline（两端 22% 渐隐），经描边路径裁剪填充水平渐变
        NSGraphicsContext.saveGraphicsState()
        let cg = NSGraphicsContext.current!.cgContext
        cg.saveGState()
        cg.addPath(path.cgPath)
        // 空心区域 = 描边轮廓：外扩 0.75 的路径与内缩 0.75 的路径 even-odd 组合
        let strokeOuter = path.copy() as! NSBezierPath
        strokeOuter.lineWidth = 3.0
        let strokeInner = path.copy() as! NSBezierPath
        strokeInner.lineWidth = 1.5
        strokeOuter.setLineDash([1, 0], count: 0, phase: 0)
        _ = strokeInner
        cg.addPath(strokeOuter.cgPath)
        cg.addPath(strokeInner.cgPath)
        cg.clip(using: .evenOdd)
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [RubickTheme.nsAccent(dark: true, alpha: 0.22).cgColor,
                                       RubickTheme.nsAccent(dark: true, alpha: 0.95).cgColor,
                                       RubickTheme.nsAccent(dark: true, alpha: 0.22).cgColor] as CFArray,
                              locations: [0, 0.5, 1])!
        cg.drawLinearGradient(grad, start: CGPoint(x: fromX, y: 0), end: CGPoint(x: toX, y: 0), options: [])
        cg.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
        // 两端 7pt 光点 + glow
        for x in [fromX, toX] {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = RubickTheme.nsAccent(dark: true, alpha: 0.8)
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = .zero
            shadow.set()
            RubickTheme.nsAccent(dark: true, alpha: 1).setFill()
            NSBezierPath(ovalIn: CGRect(x: x - 3.5, y: 40.5, width: 7, height: 7)).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawSymbol(_ name: String, in rect: CGRect, color: NSColor) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)),
              base.size.width > 0, base.size.height > 0 else { return }
        let tinted = NSImage(size: base.size, flipped: false) { bounds in
            base.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        let scale = min(rect.width / tinted.size.width, rect.height / tinted.size.height)
        let size = CGSize(width: tinted.size.width * scale, height: tinted.size.height * scale)
        tinted.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                               width: size.width, height: size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawIconButton(_ name: String, in rect: CGRect, color: NSColor) {
        NSColor(calibratedWhite: 0.04, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.width / 2, yRadius: rect.width / 2).fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        let border = NSBezierPath(roundedRect: rect, xRadius: rect.width / 2, yRadius: rect.width / 2)
        border.lineWidth = 1
        border.stroke()
        drawSymbol(name, in: rect.insetBy(dx: 6, dy: 6), color: color)
    }

    private func drawCardContent(_ item: ClipboardItem, in rect: CGRect) {
        switch item.kind {
        case .image:
            guard let image = store.thumbnail(for: item, maxPixel: 640),
                  image.size.width > 0, image.size.height > 0 else { return }
            let scale = min(rect.width / image.size.width, rect.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                  width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        case .file:
            let icon: NSImage
            if let path = item.filePath {
                icon = NSWorkspace.shared.icon(forFile: path)
            } else {
                icon = NSImage(named: NSImage.multipleDocumentsName) ?? NSImage()
            }
            let exists = item.filePath.map { FileManager.default.fileExists(atPath: $0) } ?? false
            let side = min(rect.width - 28, rect.height - 22, 62)
            let imageRect = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            icon.draw(in: imageRect, from: .zero, operation: .sourceOver,
                      fraction: exists ? 1 : 0.3, respectFlipped: true, hints: nil)
        case .text:
            let text = String((item.text ?? "").prefix(600))
            guard !text.isEmpty else { return }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.lineSpacing = 2
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.88),
                .paragraphStyle: paragraph
            ]
            (text as NSString).draw(with: rect.insetBy(dx: 12, dy: 10),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: attrs)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard expanded || isRetracting else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.setAlpha(revealAlpha)

        // 全宽深色玻璃托盘；高度固定，卡片永远在同一水平线上。
        let trayPath = NSBezierPath(roundedRect: bounds, xRadius: 26, yRadius: 26)
        RubickTheme.nsGlassFill(dark: true).setFill()
        trayPath.fill()
        NSColor.black.withAlphaComponent(0.16).setFill()
        trayPath.fill()
        RubickTheme.nsGlassBorder(dark: true, alpha: 0.9).setStroke()
        trayPath.lineWidth = 1
        trayPath.stroke()

        // 托盘标题：只有品牌图 + 随手夹，不放辅助小字。
        let logo = RubickBrand.image(size: 28)
        logo.draw(in: CGRect(x: 28, y: 14, width: 28, height: 28),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        label("随手夹", in: CGRect(x: 65, y: 18, width: 180, height: 24),
              size: 15, color: NSColor.white.withAlphaComponent(0.92), bold: true)

        // 卡片：统一的圆角玻璃缩略图，不再有文件名 / 尺寸 / 类型 / 时间等小字。
        for (i, item) in items.enumerated() {
            let rect = cardRect(i)
            if rect.maxX < -40 || rect.minX > bounds.width + 40 { continue }
            let hovered = hoveredID == item.id
            let card = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = hovered ? 18 : 10
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            shadow.shadowColor = hovered ? RubickTheme.nsAccent(dark: true, alpha: 0.45)
                                         : NSColor.black.withAlphaComponent(0.28)
            shadow.set()
            RubickTheme.nsGlassFill(dark: true).setFill()
            card.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.saveGraphicsState()
            card.addClip()
            drawCardContent(item, in: rect)
            NSGraphicsContext.restoreGraphicsState()

            RubickTheme.nsGlassBorder(dark: true, alpha: 0.9).setStroke()
            card.lineWidth = 1
            card.stroke()

            let outline = outlineAlpha[item.id] ?? 0
            if outline > 0 {
                RubickTheme.nsAccent(dark: true, alpha: outline).setStroke()
                let border = NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: -1), xRadius: 17, yRadius: 17)
                border.lineWidth = 1.6
                border.stroke()
            }

            if hovered {
                drawIconButton("xmark", in: clipRect(i), color: NSColor.white.withAlphaComponent(0.9))
                if item.kind == .image {
                    let pinned = pins[item.id]?.isVisible == true
                    drawIconButton(pinned ? "pin.slash" : "pin", in: pinRect(i),
                                   color: pinned ? green : NSColor.white.withAlphaComponent(0.9))
                }
            }

            if item.kind == .file, selectedFiles.contains(item.id) {
                green.withAlphaComponent(0.92).setFill()
                NSBezierPath(roundedRect: pinRect(i), xRadius: pinRect(i).width / 2, yRadius: pinRect(i).width / 2).fill()
                drawSymbol("checkmark", in: pinRect(i).insetBy(dx: 6, dy: 6), color: .white)
            }
        }

        if items.isEmpty {
            let rect = CGRect(x: bounds.midX - 28, y: 88, width: 56, height: 56)
            let slot = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)
            green.withAlphaComponent(0.07).setFill()
            slot.fill()
            let dashed = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)
            dashed.lineWidth = 1
            dashed.setLineDash([5, 4], count: 2, phase: 0)
            green.withAlphaComponent(0.4).setStroke()
            dashed.stroke()
            drawSymbol("plus", in: rect.insetBy(dx: 16, dy: 16), color: green.withAlphaComponent(0.9))
        }

        if receivingFiles {
            NSGraphicsContext.saveGraphicsState()
            let overlayRect = bounds.insetBy(dx: 8, dy: 8)
            let path = NSBezierPath(roundedRect: overlayRect, xRadius: 22, yRadius: 22)
            green.withAlphaComponent(0.06).setFill()
            path.fill()
            let dashed = NSBezierPath(roundedRect: overlayRect, xRadius: 22, yRadius: 22)
            dashed.lineWidth = 1.2
            dashed.setLineDash([6, 4], count: 2, phase: 0)
            green.withAlphaComponent(0.6).setStroke()
            dashed.stroke()
            let text = "松开，放入" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
                .foregroundColor: green
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                      withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        if undoDeletion != nil {
            drawIconButton("arrow.uturn.backward", in: undoRect, color: green)
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        downPoint = convert(event.locationInWindow, from: nil); beganDrag = false; pressed = nil
        pressed = items.enumerated().first(where: { cardRect($0.offset).contains(downPoint) && !clipRect($0.offset).contains(downPoint) && !($0.element.kind == .image && pinRect($0.offset).contains(downPoint)) })?.element
        if pressed == nil { panStart = downPoint; panOffset = scrollOffset }
    }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil; panStart = nil }
        guard !beganDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - downPoint.x, point.y - downPoint.y) < 6 else { return }
        if undoDeletion != nil, undoRect.contains(point) {
            let undo = undoDeletion; undoDeletion = nil; undoTimer?.invalidate(); undoTimer = nil
            undo?(); needsDisplay = true
            return
        }
        for (i, item) in items.enumerated() {
            if clipRect(i).contains(point) {
                undoTimer?.invalidate()
                InteractionHaptics.perform(.generic)
                undoDeletion = store.removeUndoable(item.id)
                undoTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                    self?.undoDeletion = nil; self?.needsDisplay = true
                }
                needsDisplay = true
                return
            }
            if item.kind == .image, pinRect(i).contains(point) {
                if let pin = pins.removeValue(forKey: item.id), pin.isVisible { PinController.shared.close(pin) }
                else if let image = store.imageFor(item) { pins[item.id] = PinController.shared.pin(image: image); Toast.shared.show("已钉图 · 再次点击图钉可关闭贴图") }
                needsDisplay = true
                return
            }
        }
        if let pressed {
            if pressed.kind == .file, event.modifierFlags.contains(.command) {
                if selectedFiles.contains(pressed.id) { selectedFiles.remove(pressed.id) } else { selectedFiles.insert(pressed.id) }
                needsDisplay = true; return
            }
            let group = pressed.kind == .file && selectedFiles.contains(pressed.id) ? items.filter { selectedFiles.contains($0.id) } : []
            selectedFiles.removeAll(); needsDisplay = true
            controller?.use(pressed, from: self, copyOnly: event.modifierFlags.contains(.option), fileSelection: group)
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        guard expanded, !dragging else { return super.rightMouseDown(with: event) }
        menuOpen = true
        defer { menuOpen = false }
        let menu = NSMenu()
        let history = NSMenuItem(title: "打开主面板", action: #selector(openHistoryFromMenu), keyEquivalent: "")
        history.target = self; menu.addItem(history)
        let collapse = NSMenuItem(title: "收起随手夹", action: #selector(collapseFromMenu), keyEquivalent: "")
        collapse.target = self; menu.addItem(collapse)
        menu.addItem(.separator())
        let usage = NSMenuItem(title: "操作提示", action: #selector(showUsage), keyEquivalent: "")
        usage.target = self; menu.addItem(usage)
        let settings = NSMenuItem(title: "打开设置…", action: #selector(openSettingsFromMenu), keyEquivalent: "")
        settings.target = self; menu.addItem(settings)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let panStart {
            if hypot(p.x - panStart.x, p.y - panStart.y) >= 3 { beganDrag = true }
            if beganDrag { setScrollOffset(panOffset - (p.x - panStart.x)) }
            return
        }
        guard !beganDrag, let item = pressed else { return }
        guard hypot(p.x - downPoint.x, p.y - downPoint.y) >= 6 else { return }
        if item.kind == .file {
            let selected = selectedFiles.contains(item.id) ? items.filter { selectedFiles.contains($0.id) } : [item]
            guard let urls = FileTransfer.urls(for: selected) else {
                Toast.shared.showImportant("选中的文件有已移动或删除的项目，请重新拖入后再拖出")
                return
            }
            let transfers = urls.enumerated().map { index, url -> NSDraggingItem in
                let drag = NSDraggingItem(pasteboardWriter: url as NSURL)
                drag.setDraggingFrame(CGRect(x: p.x - 32 + CGFloat(index) * 3, y: p.y - 32 + CGFloat(index) * 3, width: 64, height: 64), contents: NSWorkspace.shared.icon(forFile: url.path))
                return drag
            }
            beganDrag = true; dragging = true; interaction.startTaking()
            let session = beginDraggingSession(with: transfers, event: event, source: self)
            session.draggingFormation = .stack
            return
        }
        let writer: NSPasteboardWriting
        let preview: NSImage
        if item.kind == .image {
            guard let image = store.imageFor(item), let name = item.imageFile else { return }
            // File URL supports chat attachments; PNG/TIFF also support rich document editors.
            let payload = NSPasteboardItem()
            payload.setString(store.imagesDir.appendingPathComponent(name).absoluteString, forType: .fileURL)
            if let png = image.pngData() { payload.setData(png, forType: .png) }
            if let tiff = image.tiffRepresentation { payload.setData(tiff, forType: .tiff) }
            writer = payload; preview = store.thumbnail(for: item, maxPixel: 320) ?? image
        } else {
            writer = (item.text ?? "") as NSString
            preview = NSImage(size: NSSize(width: 144, height: 80), flipped: false) { rect in
                NSColor.windowBackgroundColor.setFill(); rect.fill()
                (String((item.text ?? "").prefix(80)) as NSString).draw(in: rect.insetBy(dx: 8, dy: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]); return true
            }
        }
        let drag = NSDraggingItem(pasteboardWriter: writer)
        drag.setDraggingFrame(CGRect(x: p.x - 70, y: p.y - 40, width: 140, height: 90), contents: preview)
        beganDrag = true; dragging = true; interaction.startTaking()
        beginDraggingSession(with: [drag], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false; pressed = nil; reload()
        completeTaking(accepted: operation != [])
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !(sender.draggingSource is ClotheslineView), !FileTransfer.files(from: sender.draggingPasteboard).isEmpty else { return [] }
        interaction.enterDrop(at: ProcessInfo.processInfo.systemUptime); needsDisplay = true
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard receivingFiles else { return [] }
        interaction.enterDrop(at: ProcessInfo.processInfo.systemUptime)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        interaction.leaveDrop(at: ProcessInfo.processInfo.systemUptime); needsDisplay = true
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { receivingFiles }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = FileTransfer.files(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { interaction.cancelDrop(); return false }
        receiveExternalFiles(urls)
        return true
    }
    /// 屏幕上缘接取条转发的挂入路径，与绳面拖入完全一致。
    func receiveExternalFiles(_ urls: [URL]) {
        InteractionHaptics.perform(.levelChange)
        let count = store.addFiles(urls.map(\.path), sourceApp: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        guard count > 0 else { return }
        controller?.noteDropAccepted()
        receiptCount = count
        interaction.received(at: ProcessInfo.processInfo.systemUptime)
        controller?.setExpanded(true, view: self, manual: false)
        reload()
        Toast.shared.show("已暂存 \(count) 个文件")
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { needsDisplay = true }

    override func scrollWheel(with event: NSEvent) {
        guard expanded, !dragging else { return }
        let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        guard abs(delta) > 0.3, Date().timeIntervalSince(lastScroll) > 0.016 else { return }
        lastScroll = Date()
        setScrollOffset(scrollOffset + delta * 2.2)
    }
}
