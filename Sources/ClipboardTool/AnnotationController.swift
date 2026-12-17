import AppKit
import SwiftUI
import CoreImage

// MARK: - 截图标注编辑器（v2.0，功能清单 12.1）
// 7 工具 + 颜色/线宽 + 撤销重做 + 全部快捷键可配置（AnnotateKeyConfig）

struct Annotation: Identifiable, Equatable {
    enum Tool: String, CaseIterable {
        case rect, ellipse, arrow, pen, text, step, mosaic, highlight, smudge

        var symbol: String {
            switch self {
            case .rect: return "rectangle"
            case .ellipse: return "oval"
            case .arrow: return "arrow.up.right"
            case .pen: return "scribble"
            case .text: return "textformat"
            case .step: return "number.circle"
            case .mosaic: return "square.grid.3x3"
            case .highlight: return "highlighter"
            case .smudge: return "paintbrush.pointed"
            }
        }
        var label: String {
            switch self {
            case .rect: return "矩形"
            case .ellipse: return "椭圆"
            case .arrow: return "箭头"
            case .pen: return "画笔"
            case .text: return "文字"
            case .step: return "序号"
            case .mosaic: return "马赛克"
            case .highlight: return "高亮"
            case .smudge: return "涂抹打码"
            }
        }
    }

    let id = UUID()
    var tool: Tool
    var rect: CGRect = .zero          // 归一化到图片（原点左上）
    var points: [CGPoint] = []        // 画笔路径（归一化）
    var text: String = ""
    var colorIndex: Int = RubickSpec.defaultColorIndex
    var lineWidth: CGFloat = 4        // 创建时的显示点宽
    var cornerRadius: CGFloat = 0     // 矩形圆角（显示点，0 = 直角）
    var blockSize: CGFloat = 16       // 马赛克颗粒（像素）
    var mosaicStyle: Int = 0          // 0 像素 / 1 模糊 / 2 色块
    var fillOpacity: CGFloat = 0.35   // 高亮透明度
    var highlightEllipse: Bool = false // 高亮形状：false 方形 / true 圆形
    var startPoint: CGPoint = .zero   // 箭头起点（归一化）
    var endPoint: CGPoint = .zero     // 箭头终点（归一化）
    var fontSize: CGFloat = 16        // 文字工具字号（显示点）
    var displaySize: CGSize = .zero   // 创建时图片显示尺寸（用于展平缩放）
}

/// 标注工具与快捷键动作的单源映射（旧卡片编辑器 + 原地编辑器共用）。
enum AnnotationToolBindings {
    static let all: [(action: AnnotateKeyConfig.Action, tool: Annotation.Tool)] = [
        (.toolRect, .rect), (.toolEllipse, .ellipse), (.toolArrow, .arrow),
        (.toolPen, .pen), (.toolText, .text), (.toolMosaic, .mosaic),
        (.toolHighlight, .highlight), (.toolSmudge, .smudge)
    ]
}

// MARK: - 编辑器共享状态（供视图绑定 + 控制器快捷键驱动）

final class AnnotateModel: ObservableObject {
    /// nil = 未选择工具（截图后默认待机，选工具后才可绘制）
    @Published var tool: Annotation.Tool? = nil
    @Published var colorIndex = RubickSpec.defaultColorIndex
    @Published var lineWidth: CGFloat = 4
    @Published var fontSize: CGFloat = 16
    @Published var cornerRadius: CGFloat = 0
    @Published var blockSize: CGFloat = 16     // 马赛克颗粒
    @Published var mosaicStyle: Int = 0        // 0 像素 / 1 模糊 / 2 色块
    @Published var fillOpacity: CGFloat = 0.35 // 高亮透明度
    @Published var highlightEllipse: Bool = false // 高亮形状
    @Published var annotations: [Annotation] = []
    @Published var redoStack: [[Annotation]] = []
    /// 选中模型（WP6：与 Inline 画布 selectedID 同名同义）
    @Published var selectedID: UUID?
    private var undoStack: [[Annotation]] = []
    @Published var textEditing: (id: UUID, position: CGPoint)?
    @Published var textDraft = ""
    @Published var imageRect: CGRect = .zero
    @Published var ocrText: String?
    @Published var translatedText: String?
    weak var panelTextView: NSTextView?

    func commit(_ a: Annotation) {
        undoStack.append(annotations)   // 状态快照：单删中间笔后 undo 链依旧完整
        annotations.append(a)
        redoStack.removeAll()
    }

    /// 拖移/删除前的检查点（动作本体不再压栈）
    func checkpoint() {
        undoStack.append(annotations)
        redoStack.removeAll()
    }

    func undo() {
        textEditing = nil
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(annotations)
        annotations = prev
        selectedID = nil
    }

    func redo() {
        textEditing = nil
        guard let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        annotations = next
        selectedID = nil
    }

    // MARK: 选中模型（WP6）

    /// ⌫/Delete：删除当前选中（入状态快照 undo 栈）
    func deleteSelected() {
        guard let sid = selectedID, annotations.contains(where: { $0.id == sid }) else { return }
        checkpoint()
        annotations.removeAll { $0.id == sid }
        selectedID = nil
    }

    /// 选中图形整体平移（检查点由视图在拖移首次改变时压入）
    func moveSelected(by delta: CGPoint) {
        guard let sid = selectedID,
              let i = annotations.firstIndex(where: { $0.id == sid }) else { return }
        var a = annotations[i]
        a.rect.origin.x += delta.x
        a.rect.origin.y += delta.y
        for idx in a.points.indices {
            a.points[idx].x += delta.x
            a.points[idx].y += delta.y
        }
        a.startPoint.x += delta.x
        a.startPoint.y += delta.y
        a.endPoint.x += delta.x
        a.endPoint.y += delta.y
        annotations[i] = a
    }

    /// Esc 逐层退出的阶段（交互规范铁律 1）：供键监听执行 + 测试断言顺序
    enum EditorEscStage { case closeSidePanel, clearSelection, resetTool, undoStroke, cancelEditor }
    func nextEscStage() -> EditorEscStage {
        if sidePanelText != nil { return .closeSidePanel }
        if selectedID != nil { return .clearSelection }
        if tool != nil { return .resetTool }
        if !annotations.isEmpty { return .undoStroke }
        return .cancelEditor
    }

    /// 形状命中（归一化坐标，自上而下）：rect 系用外扩包含，pen/arrow 用点到折线/线段距离
    func hitShape(at p: CGPoint) -> Annotation? {
        for a in annotations.reversed() {
            guard a.tool != .text else { continue }
            switch a.tool {
            case .arrow:
                if Self.distToSegment(p, a.startPoint, a.endPoint) < 0.012 { return a }
            case .pen:
                if a.points.count > 1 {
                    for k in 0..<(a.points.count - 1) where Self.distToSegment(p, a.points[k], a.points[k + 1]) < 0.012 {
                        return a
                    }
                } else if a.points.count == 1, hypot(p.x - a.points[0].x, p.y - a.points[0].y) < 0.012 {
                    return a
                }
            case .smudge:
                let size = a.displaySize
                guard size.width > 0, size.height > 0 else { break }
                let point = CGPoint(x: p.x * size.width, y: p.y * size.height)
                let pts = a.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                let radius = max(a.lineWidth * 2, 2)
                if pts.count > 1 {
                    for k in 0..<(pts.count - 1) where Self.distToSegment(point, pts[k], pts[k + 1]) <= radius {
                        return a
                    }
                } else if let first = pts.first, hypot(point.x - first.x, point.y - first.y) <= radius {
                    return a
                }
            default:
                let pad = 0.012
                if CGRect(x: a.rect.minX - pad, y: a.rect.minY - pad,
                          width: a.rect.width + pad * 2, height: a.rect.height + pad * 2).contains(p) {
                    return a
                }
            }
        }
        return nil
    }

    private static func distToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    var sidePanelText: String? {
        translatedText ?? ocrText
    }

    func closeSidePanel() {
        ocrText = nil
        translatedText = nil
    }

    /// 识图：对原始截图整图做 OCR，结果显示在侧面板
    func runOCR(on image: NSImage) {
        closeSidePanel()
        Toast.shared.show("正在识别文字…")
        OCRService.shared.recognize(image: image) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let r):
                    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        Toast.shared.showImportant("未识别到文字")
                        return
                    }
                    self.ocrText = text
                    self.translatedText = nil
                case .failure(let err):
                    Toast.shared.showFailure("识别失败：\(err.localizedDescription)")
                }
            }
        }
    }

    /// 识图并整段翻译（工具栏「翻译」按钮）：对合成画面 OCR，成功后自动接整段翻译
    func ocrThenTranslate(on image: NSImage) {
        closeSidePanel()
        Toast.shared.show("正在识别文字…")
        OCRService.shared.recognize(image: image) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let r):
                    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        Toast.shared.showImportant("未识别到文字")
                        return
                    }
                    self.ocrText = text
                    self.translatedText = nil
                    self.translateSideSelection()
                case .failure(let err):
                    Toast.shared.showFailure("识别失败：\(err.localizedDescription)")
                }
            }
        }
    }

    /// 翻译：优先翻译侧面板文本视图中选中的文字，否则翻译全部识别文本
    func translateSideSelection() {
        let whole = sidePanelText
        var text: String?
        if let tv = panelTextView {
            let full = tv.string as NSString
            let sel = tv.selectedRange()
            if sel.length > 0 && NSMaxRange(sel) <= full.length {
                text = full.substring(with: sel)
            }
        }
        let target = text ?? whole
        guard let target = target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Toast.shared.showImportant("没有可翻译的文字")
            return
        }
        Toast.shared.showLoading("翻译中…（\(TranslationService.shared.engineLabel)）")
        TranslationService.shared.translate(target) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let t):
                    Toast.shared.hide()
                    self.ocrText = self.ocrText ?? target
                    self.translatedText = t
                case .failure(let err):
                    Toast.shared.hide()
                    Toast.shared.showFailure("翻译失败：\(err.localizedDescription)")
                }
            }
        }
    }

    /// 点击已有文字 → 进入编辑态
    func beginEditingText(_ a: Annotation) {
        textEditing = (a.id, a.rect.origin)
        textDraft = a.text
    }

    /// 提交文字：已有注释则更新，否则新建；清空文本 = 删除该注释
    func commitText() {
        let text = textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let editing = textEditing else { return }
        let id = editing.id
        let pos = editing.position
        textEditing = nil
        if let idx = annotations.firstIndex(where: { $0.id == id }) {
            if text.isEmpty {
                annotations.remove(at: idx)
            } else {
                var a = annotations[idx]
                a.text = text
                a.fontSize = fontSize
                a.colorIndex = colorIndex
                a.rect.origin = pos
                annotations[idx] = a
            }
            return
        }
        guard !text.isEmpty else { return }
        var a = Annotation(tool: .text)
        a.rect = CGRect(origin: pos, size: .zero)
        a.text = text
        a.colorIndex = colorIndex
        a.lineWidth = lineWidth
        a.fontSize = fontSize
        a.displaySize = imageRect.size
        commit(a)
    }

    /// 拖动文字：整体赋值触发发布
    func updateTextPosition(id: UUID, to p: CGPoint) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        var a = annotations[idx]
        a.rect.origin = p
        annotations[idx] = a
    }
}

final class AnnotationController {
    static let shared = AnnotationController()

    /// Shift 锁定：以起点为锚的正方形
    static func squareRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        let side = max(abs(b.x - a.x), abs(b.y - a.y))
        return CGRect(x: b.x >= a.x ? a.x : a.x - side,
                      y: b.y >= a.y ? a.y : a.y - side,
                      width: side, height: side)
    }

    /// Shift 锁定：箭头方向对齐 45° 倍角
    static func snap45(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 0.5 else { return b }
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
        return CGPoint(x: a.x + cos(snapped) * len, y: a.y + sin(snapped) * len)
    }

    private var window: NSWindow?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var completion: ((NSImage) -> Void)?
    private var model: AnnotateModel?
    private var currentImage: NSImage?
    /// 本次编辑是否套用截图美化（给已美化贴图原位标注时不重复加壳）
    private var allowBeautify = true

    /// 标注内容色板：用户画在截图上的笔画颜色（红/黄/白/黑为标注内容色，非 UI 主题色）——
    /// 设计裁决 WP5：保留字面值，不入 RubickTheme/白名单豁免。
    static let palette: [NSColor] = [
        NSColor(red: 0.18, green: 0.80, blue: 0.44, alpha: 1),   // 祖母绿
        NSColor(red: 1.00, green: 0.36, blue: 0.36, alpha: 1),   // 红
        NSColor(red: 1.00, green: 0.82, blue: 0.29, alpha: 1),   // 黄
        NSColor.white,                                            // 白
        NSColor.black                                             // 黑
    ]

    private init() {}

    /// at：截图选区（AppKit 全局坐标，左下原点）——编辑器原地弹出；nil 时贴鼠标
    func show(image: NSImage, at rect: CGRect? = nil, beautify: Bool = true, completion: @escaping (NSImage) -> Void) {
        self.completion = completion
        self.currentImage = image
        self.allowBeautify = beautify
        let m = AnnotateModel()
        model = m

        // 用选区所在屏（多屏下 NSScreen.main 是焦点屏，会弹到主屏）
        let anchorRect = rect ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        let screen = screenContaining(NSPoint(x: anchorRect.midX, y: anchorRect.midY))
            ?? NSScreen.screens.first
        guard let screen else { return }
        let vis = screen.visibleFrame
        let chromeH: CGFloat = 178   // 头部拖动条 + 两行工具栏 + 间距
        let pad: CGFloat = 24
        let maxW = min(vis.width * 0.88, image.size.width)
        let maxH = min(vis.height * 0.8, image.size.height + chromeH)
        let s = min(maxW / max(image.size.width, 1), maxH / max(image.size.height, 1), 1)
        let dispW = max(image.size.width * s, 60)
        let dispH = max(image.size.height * s, 40)
        let winW = max(dispW + pad, 540)
        let winH = dispH + chromeH

        let view = AnnotateEditorView(
            image: image,
            displaySize: CGSize(width: dispW, height: dispH),
            model: m,
            allowBeautify: beautify,
            onMoveTo: { [weak self] x, y in
                self?.window?.setFrameOrigin(NSPoint(x: x, y: y))
            },
            onConfirm: { [weak self] annotated in self?.finish(annotated) },
            onCancel: { [weak self] in self?.cancel() }
        )
        if window == nil {
            let w = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: winW, height: winH),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            w.level = .floating
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.backgroundColor = .clear
            w.isOpaque = false
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.setContentSize(NSSize(width: winW, height: winH))
        window?.contentView = NSHostingView(rootView: view)

        // 定位：优先选区原地（含工具栏下方空间）；无选区贴鼠标
        let origin: NSPoint
        if let r = rect {
            origin = NSPoint(x: r.minX - 12, y: r.minY - chromeH - 12)
        } else {
            let mp = NSEvent.mouseLocation
            origin = NSPoint(x: mp.x - winW / 2, y: mp.y - winH + 20)
        }
        var o = origin
        o.x = min(max(o.x, vis.minX + 8), vis.maxX - winW - 8)
        o.y = min(max(o.y, vis.minY + 8), vis.maxY - winH - 8)
        window?.setFrameOrigin(o)
        window?.makeKeyAndOrderFront(nil)
        installKeyMonitor(model: m)
    }

    /// 编辑器窗口当前全局 frame（拖动用）
    var currentFrame: CGRect? { window?.frame }

    private func installKeyMonitor(model: AnnotateModel) {
        if let mk = keyMonitor { NSEvent.removeMonitor(mk) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.isVisible == true else { return event }
            let fr = NSApp.keyWindow?.firstResponder
            let ak = AnnotateKeyConfig.shared

            // 侧面板文本视图：T 翻译选中 / Esc 关面板 / 其余放行（⌘C 可用）
            if let tv = fr as? NSTextView, tv === model.panelTextView {
                if ak.matches(.translate, event: event) {
                    model.translateSideSelection()
                    return nil
                }
                if event.keyCode == 53 {
                    model.closeSidePanel()
                    return nil
                }
                return event
            }
            // 文字标注输入中：放行（Esc 取消输入）
            if fr is NSTextView {
                if event.keyCode == 53 {
                    // ⎋ 退出编辑态：提交草稿而不是丢弃（空草稿自然无操作，误输可 ⌘Z 撤销）
                    model.commitText()
                    return nil
                }
                return event
            }
            // 侧面板打开时 Esc 先关面板
            if event.keyCode == 53 && model.sidePanelText != nil {
                model.closeSidePanel()
                return nil
            }
            if ak.matches(.confirm, event: event) { self.confirm(); return nil }
            // ⌫/Delete 删除当前选中（交互规范铁律 4；含前向删除 117）
            if event.keyCode == 51 || event.keyCode == 117, model.selectedID != nil {
                model.deleteSelected()
                return nil
            }
            if ak.matches(.cancel, event: event) {
                // Esc 逐层退出（交互规范铁律 1）：选中 → 工具 → 撤图形 → 关编辑器
                switch model.nextEscStage() {
                case .closeSidePanel: model.closeSidePanel()
                case .clearSelection: model.selectedID = nil
                case .resetTool: model.tool = nil
                case .undoStroke: model.undo()
                case .cancelEditor: self.cancel()
                }
                return nil
            }
            if ak.matches(.undo, event: event) { model.undo(); return nil }
            if ak.matches(.redo, event: event) { model.redo(); return nil }
            if ak.matches(.ocr, event: event) {
                if let img = self.currentImage {
                    let composite = Self.flatten(image: img, annotations: model.annotations) ?? img
                    model.runOCR(on: composite)
                }
                return nil
            }
            if ak.matches(.translate, event: event) {
                model.translateSideSelection()
                return nil
            }
            for (action, tool) in AnnotationToolBindings.all where ak.matches(action, event: event) {
                model.tool = tool
                return nil
            }
            return event
        }

        // 全局监听兜底：编辑器打开时应用未激活也能响应按键
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.isVisible == true else { return }
            DispatchQueue.main.async { self.handleGlobalEditorKey(event, model: model) }
        }
    }

    private func handleGlobalEditorKey(_ event: NSEvent, model: AnnotateModel) {
        let ak = AnnotateKeyConfig.shared
        if event.keyCode == 53 {
            if model.sidePanelText != nil { model.closeSidePanel() }
            else if !model.annotations.isEmpty { model.undo() }
            else { cancel() }
            return
        }
        if ak.matches(.confirm, event: event) { confirm(); return }
        if ak.matches(.undo, event: event) { model.undo(); return }
        if ak.matches(.redo, event: event) { model.redo(); return }
        if ak.matches(.ocr, event: event) {
            if let img = currentImage {
                let composite = Self.flatten(image: img, annotations: model.annotations) ?? img
                model.runOCR(on: composite)
            }
            return
        }
        if ak.matches(.translate, event: event) { model.translateSideSelection(); return }
        for (action, tool) in AnnotationToolBindings.all where ak.matches(action, event: event) {
            model.tool = tool
            return
        }
    }

    /// 调试用：展平当前标注为成品图
    func debugFlattenedImage() -> NSImage? {
        guard let m = model, let img = currentImage else { return nil }
        return Self.flatten(image: img, annotations: m.annotations)
    }

    /// 调试用：注入样例标注（箭头/马赛克/文字），供自拍验证渲染
    func debugAddSampleAnnotations() {
        guard let m = model else { return }
        var arrow = Annotation(tool: .arrow)
        arrow.startPoint = CGPoint(x: 0.15, y: 0.8)
        arrow.endPoint = CGPoint(x: 0.75, y: 0.25)
        arrow.colorIndex = 0
        arrow.lineWidth = 4
        arrow.displaySize = m.imageRect.size
        m.commit(arrow)
        var mos = Annotation(tool: .mosaic)
        mos.rect = CGRect(x: 0.55, y: 0.55, width: 0.4, height: 0.35)
        mos.mosaicStyle = 0
        mos.displaySize = m.imageRect.size
        m.commit(mos)
        var blurAnn = Annotation(tool: .mosaic)
        blurAnn.rect = CGRect(x: 0.2, y: 0.02, width: 0.25, height: 0.18)
        blurAnn.mosaicStyle = 1
        blurAnn.displaySize = m.imageRect.size
        m.commit(blurAnn)
        var txt = Annotation(tool: .text)
        txt.rect = CGRect(origin: CGPoint(x: 0.05, y: 0.08), size: .zero)
        txt.text = "你好世界 Hello"
        txt.colorIndex = 3
        txt.fontSize = 24
        txt.displaySize = m.imageRect.size
        m.commit(txt)
        var step1 = Annotation(tool: .step)
        step1.rect = CGRect(origin: CGPoint(x: 0.08, y: 0.5), size: .zero)
        step1.text = "1"
        step1.fontSize = 18
        step1.displaySize = m.imageRect.size
        m.commit(step1)
        var step2 = Annotation(tool: .step)
        step2.rect = CGRect(origin: CGPoint(x: 0.25, y: 0.68), size: .zero)
        step2.text = "2"
        step2.fontSize = 18
        step2.displaySize = m.imageRect.size
        m.commit(step2)
    }

    private func confirm() {
        guard let m = model, let img = currentImage else { return }
        m.commitText()
        let flat = Self.flatten(image: img, annotations: m.annotations) ?? img
        let out = allowBeautify ? BeautifyRenderer.render(flat, options: BeautifySettings.shared.options) : flat
        finish(out)
    }

    private func finish(_ image: NSImage) {
        teardown()
        completion?(image)
        completion = nil
    }

    private func cancel() {
        teardown()
        completion = nil
    }

    private func teardown() {
        window?.orderOut(nil)
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        model = nil
        currentImage = nil
    }

    // MARK: 展平（标注烘焙进图片）

    static func flatten(image: NSImage, annotations: [Annotation]) -> NSImage? {
        let size = image.size
        let baseCG = image.cgImage()
        // 以源图真实像素密度建位图（Retina 2x 不再减半）；rep.size 保持点尺寸，绘制坐标不变
        let pw = max(baseCG?.width ?? 0, Int(size.width), 1)
        let ph = max(baseCG?.height ?? 0, Int(size.height), 1)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: size))
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for a in annotations {
            draw(a, imageSize: size, baseCG: baseCG, ctx: ctx)
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: size)
        out.addRepresentation(rep)
        return out
    }

    static func draw(_ a: Annotation, imageSize: CGSize, baseCG: CGImage?, ctx: CGContext) {
        let scale = imageSize.width / max(a.displaySize.width, 1)
        let lw = max(a.lineWidth * scale, 1)
        let color = palette[a.colorIndex]
        let r = CGRect(x: a.rect.minX * imageSize.width,
                       y: (1 - a.rect.maxY) * imageSize.height,
                       width: a.rect.width * imageSize.width,
                       height: a.rect.height * imageSize.height)
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.withAlphaComponent(0.3).cgColor)
        ctx.setLineWidth(lw)

        switch a.tool {
        case .rect:
            let rad = a.cornerRadius * scale
            if rad > 0.5 {
                ctx.addPath(CGPath(roundedRect: r.insetBy(dx: lw / 2, dy: lw / 2),
                                   cornerWidth: rad, cornerHeight: rad, transform: nil))
                ctx.strokePath()
            } else {
                ctx.stroke(r.insetBy(dx: lw / 2, dy: lw / 2))
            }
        case .ellipse:
            ctx.strokeEllipse(in: r.insetBy(dx: lw / 2, dy: lw / 2))
        case .arrow:
            let hasDir = (a.startPoint != .zero || a.endPoint != .zero)
            let sPt = hasDir
                ? CGPoint(x: a.startPoint.x * imageSize.width, y: (1 - a.startPoint.y) * imageSize.height)
                : CGPoint(x: r.minX, y: r.minY)
            let ePt = hasDir
                ? CGPoint(x: a.endPoint.x * imageSize.width, y: (1 - a.endPoint.y) * imageSize.height)
                : CGPoint(x: r.maxX, y: r.maxY)
            drawArrow(from: sPt, to: ePt, ctx: ctx, color: color, minHead: max(12 * scale, 4))
        case .pen:
            guard a.points.count > 1 else { break }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: a.points[0].x * imageSize.width,
                                  y: (1 - a.points[0].y) * imageSize.height))
            for p in a.points.dropFirst() {
                path.addLine(to: CGPoint(x: p.x * imageSize.width,
                                         y: (1 - p.y) * imageSize.height))
            }
            ctx.addPath(path)
            ctx.strokePath()
        case .smudge:
            let path = smudgePath(points: a.points, imageSize: imageSize,
                                  radius: smudgeRadius(for: a, imageSize: imageSize))
            guard !path.isEmpty else { break }
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            drawMosaic(path.boundingBoxOfPath, imageSize: imageSize, baseCG: baseCG,
                       blockSize: max(a.blockSize, 8), blur: false)
            ctx.restoreGState()
        case .text:
            let font = NSFont.systemFont(ofSize: max(a.fontSize * scale, 10), weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            (a.text as NSString).draw(at: CGPoint(x: r.minX, y: r.minY), withAttributes: attrs)
        case .mosaic:
            if a.mosaicStyle == 2 {
                ctx.setFillColor(color.withAlphaComponent(0.85).cgColor)
                ctx.fill(r)
            } else {
                drawMosaic(r, imageSize: imageSize, baseCG: baseCG,
                           blockSize: a.blockSize, blur: a.mosaicStyle == 1)
            }
        case .highlight:
            ctx.setFillColor(color.withAlphaComponent(a.fillOpacity).cgColor)
            if a.highlightEllipse {
                ctx.fillEllipse(in: r)
            } else {
                ctx.fill(r)
            }
        case .step:
            // 白底黑字圆号，数字精确居中（无引线——用户反馈观感差）
            let c = CGPoint(x: a.rect.origin.x * imageSize.width,
                            y: (1 - a.rect.origin.y) * imageSize.height)
            let radius = max(a.fontSize * scale * 0.75, 10)
            let circle = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillEllipse(in: circle)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.8))
            ctx.setLineWidth(max(1.2 * scale, 1))
            ctx.strokeEllipse(in: circle)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: radius * 1.05, weight: .bold),
                .foregroundColor: NSColor.black
            ]
            let ts = (a.text as NSString).size(withAttributes: attrs)
            // CG 底部原点：draw(at:) 的 y 为文本基线，文字向上延伸 → 垂直居中取 cy - h/2（实测校准）
            let origin = CGPoint(x: circle.midX - ts.width / 2,
                                 y: circle.midY - ts.height / 2)
            (a.text as NSString).draw(at: origin, withAttributes: attrs)
        }
    }

    private static func drawArrow(from start: CGPoint, to tip: CGPoint, ctx: CGContext, color: NSColor, minHead: CGFloat = 12) {
        ctx.saveGState()
        let angle = atan2(tip.y - start.y, tip.x - start.x)
        let len = hypot(tip.x - start.x, tip.y - start.y)
        let headLen = max(len * 0.22, minHead * 1.3)
        let headHalf = headLen * 0.5
        let base = CGPoint(x: tip.x - cos(angle) * headLen, y: tip.y - sin(angle) * headLen)
        let perp = angle + .pi / 2
        // 实心三角头（闭合填充，替代开口 V 线头）
        ctx.move(to: tip)
        ctx.addLine(to: CGPoint(x: base.x + cos(perp) * headHalf, y: base.y + sin(perp) * headHalf))
        ctx.addLine(to: CGPoint(x: base.x - cos(perp) * headHalf, y: base.y - sin(perp) * headHalf))
        ctx.closePath()
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
        // 圆帽箭杆，接到头底
        ctx.move(to: start)
        ctx.addLine(to: base)
        ctx.setLineCap(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 涂抹打码半径（显示点 → 图像坐标点；与预览共用，保证导出一致）
    static func smudgeRadius(for a: Annotation, imageSize: CGSize) -> CGFloat {
        max(a.lineWidth * (imageSize.width / max(a.displaySize.width, 1)) * 2, 2)
    }

    /// 涂抹轨迹的圆形并集（图像坐标，左下原点）
    static func smudgePath(points: [CGPoint], imageSize: CGSize, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for p in points {
            path.addEllipse(in: CGRect(x: p.x * imageSize.width - radius,
                                       y: (1 - p.y) * imageSize.height - radius,
                                       width: radius * 2, height: radius * 2))
        }
        return path
    }

    /// 共享 CI 上下文（每次新建会在多块马赛克时反复分配，卡顿+内存峰值）
    private static let sharedCIContext = CIContext()

    private static func drawMosaic(_ r: CGRect, imageSize: CGSize, baseCG: CGImage?, blockSize: CGFloat = 16, blur: Bool = false) {
        guard let baseCG = baseCG else {
            NSColor.gray.withAlphaComponent(0.5).setFill()
            NSBezierPath(rect: r).fill()
            return
        }
        let scalePx = CGFloat(baseCG.width) / imageSize.width
        // r 已是 CG（底部原点）坐标；CIImage(cgImage:) 的取窗同为底部原点，直接按 minY 取，
        // 不可再按 (H - maxY) 翻转——那会把打码内容取成垂直镜像区域（打码失效）
        let cropPx = CGRect(x: r.minX * scalePx,
                            y: r.minY * scalePx,
                            width: r.width * scalePx,
                            height: r.height * scalePx)
        var ci = CIImage(cgImage: baseCG).cropped(to: cropPx)
        if blur {
            ci = ci.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 12])
        } else {
            // 颗粒 = blockSize 点 × 像素密度，与预览观感一致
            let blockPx = max(blockSize * scalePx, 8)
            ci = ci.applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: blockPx])
        }
        if let cg = sharedCIContext.createCGImage(ci, from: ci.extent) {
            NSImage(cgImage: cg, size: r.size).draw(in: r)
        }
    }
}

// MARK: - 编辑器视图（紧凑悬浮卡片：原地弹出 + 祖母绿荧光，非全屏）

struct AnnotateEditorView: View {
    let image: NSImage
    let displaySize: CGSize      // 图片显示尺寸
    @ObservedObject var model: AnnotateModel
    let allowBeautify: Bool
    let onMoveTo: (CGFloat, CGFloat) -> Void
    let onConfirm: (NSImage) -> Void
    let onCancel: () -> Void

    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var penPath: [CGPoint] = []
    @State private var grabOffset: CGPoint?
    @State private var hoveredHelp: String?
    @State private var hoveredButton: String?
    @State private var dragTextID: UUID?
    @State private var dragTextStart: CGPoint?
    // WP6 选中拖移
    @State private var dragMoveID: UUID?
    @State private var dragMoveStart: CGPoint?
    @State private var dragMoveLast: CGPoint?
    @State private var moveCheckpointed = false
    @State private var showBeautify = false
    @State private var beautifySource: NSImage?
    @FocusState private var textFocused: Bool

    @ObservedObject private var keys = AnnotateKeyConfig.shared

    private var imageRect: CGRect { CGRect(origin: .zero, size: displaySize) }

    private func keyDisplay(_ action: AnnotateKeyConfig.Action) -> String {
        keys.keys[action]?.display ?? "?"
    }

    var body: some View {
        VStack(spacing: 8) {
            header
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: displaySize.width, height: displaySize.height)
                    .shadow(color: .black.opacity(0.4), radius: 6, y: 2)

                Canvas { ctx, _ in
                    for a in model.annotations
                    where model.textEditing?.id != a.id { drawPreview(&ctx, a, imageRect: imageRect) }
                    // WP6 选中高亮：1.5pt 主色包围盒 + 外圈虚线（恒暗浮层主色）
                    if let sid = model.selectedID, let a = model.annotations.first(where: { $0.id == sid }) {
                        let r = selectionBBox(a, imageRect: imageRect)
                        let accent = Color(nsColor: RubickTheme.nsAccent(dark: true))
                        ctx.stroke(Path(roundedRect: r, cornerRadius: 3),
                                   with: .color(accent), lineWidth: 1.5)
                        ctx.stroke(Path(r.insetBy(dx: -3, dy: -3)),
                                   with: .color(accent.opacity(0.7)),
                                   style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }
                    if (model.tool == .pen || model.tool == .smudge) && penPath.count > 1 {
                        var a = Annotation(tool: model.tool == .smudge ? .smudge : .pen)
                        a.points = penPath
                        a.colorIndex = model.colorIndex
                        a.lineWidth = model.lineWidth
                        a.displaySize = displaySize
                        drawPreview(&ctx, a, imageRect: imageRect)
                    } else if let p = inProgress() {
                        drawPreview(&ctx, p, imageRect: imageRect)
                    }
                    if let editing = model.textEditing, !model.textDraft.isEmpty {
                        var a = Annotation(tool: .text)
                        a.rect = CGRect(origin: editing.position, size: .zero)
                        a.text = model.textDraft
                        a.colorIndex = model.colorIndex
                        a.fontSize = model.fontSize
                        a.displaySize = displaySize
                        drawPreview(&ctx, a, imageRect: imageRect)
                    }
                }
                .frame(width: displaySize.width, height: displaySize.height)
                .allowsHitTesting(false)

                if let editing = model.textEditing {
                    TextField("输入文字…", text: $model.textDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: model.fontSize, weight: .semibold))
                        .foregroundStyle(Color(AnnotationController.palette[model.colorIndex]))
                        .focused($textFocused)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(width: 240, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.7)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: RubickTheme.nsAccent(dark: true)), lineWidth: 1))
                        .position(x: min(displaySize.width - 120, max(120, editing.position.x * displaySize.width + 120)),
                                  y: min(displaySize.height - 12, max(14, editing.position.y * displaySize.height + 10)))
                        .onSubmit { model.commitText() }
                }

                if model.sidePanelText != nil {
                    EditorSidePanel(model: model)
                        .frame(width: min(330, displaySize.width), height: displaySize.height)
                }
            }
            .frame(width: displaySize.width, height: displaySize.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let p = clamp(v.startLocation)
                        // WP6：无工具时命中图形 → 选中并进入拖移；空白 → 取消选中
                        if dragStart == nil, dragTextID == nil, dragMoveID == nil, model.tool == nil {
                            let hit = model.hitShape(at: normalize(p))
                            if hit != nil {
                                dragMoveID = hit?.id
                                dragMoveLast = p
                                moveCheckpointed = false
                                model.selectedID = hit?.id
                                model.commitText()
                                return
                            }
                            model.selectedID = nil
                        }
                        // 首次按下：仅未选工具或文字工具时才命中已有文字 → 拖动它；
                        // 否则形状工具从文字上起笔会被劫持成拖字
                        if dragStart == nil, dragTextID == nil,
                           model.tool == nil || model.tool == .text,
                           let hit = hitTextAnnotation(at: normalize(p)) {
                            dragTextID = hit.id
                            dragTextStart = p
                            model.commitText()
                            hoveredHelp = "文字：按住拖动移动 · 点击编辑内容"
                            return
                        }
                        if let id = dragTextID {
                            model.updateTextPosition(id: id, to: normalize(clamp(v.location)))
                            return
                        }
                        // WP6：选中图形整体拖移（首次位移压检查点，增量平移）
                        if let id = dragMoveID {
                            if !moveCheckpointed { model.checkpoint(); moveCheckpointed = true }
                            let now = clamp(v.location)
                            let last = dragMoveLast ?? dragMoveStart ?? now
                            let delta = CGPoint(x: (now.x - last.x) / max(displaySize.width, 1),
                                                y: (now.y - last.y) / max(displaySize.height, 1))
                            dragMoveLast = now
                            model.moveSelected(by: delta)
                            return
                        }
                        model.commitText()
                        dragStart = dragStart ?? p
                        dragCurrent = clamp(v.location)
                        if model.tool == .pen || model.tool == .smudge {
                            let n = normalize(clamp(v.location))
                            if let last = penPath.last {
                                if hypot(n.x - last.x, n.y - last.y) > 0.002 { penPath.append(n) }
                            } else {
                                penPath = [n]
                            }
                        }
                    }
                    .onEnded { v in
                        if dragMoveID != nil {
                            // 单击保持选中（<6pt 未拖）；拖动已完成整体移动
                            dragMoveID = nil; dragMoveLast = nil; moveCheckpointed = false
                            return
                        }
                        if let id = dragTextID {
                            let moved = hypot(v.location.x - (dragTextStart?.x ?? v.location.x),
                                              v.location.y - (dragTextStart?.y ?? v.location.y))
                            dragTextID = nil
                            dragTextStart = nil
                            if moved < 6,
                               let idx = model.annotations.firstIndex(where: { $0.id == id }) {
                                model.beginEditingText(model.annotations[idx])
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { textFocused = true }
                            }
                            return
                        }
                        dragCurrent = clamp(v.location)
                        defer { dragStart = nil; dragCurrent = nil; penPath = [] }
                        guard let start = dragStart else { return }
                        var end = dragCurrent ?? start
                        if model.tool == .text {
                            let normStart = normalize(start)
                            if hypot(start.x - end.x, start.y - end.y) < 6 {
                                model.commitText()   // 先落上一个草稿，避免切换新文字位时静默丢字
                                model.textDraft = ""
                                model.textEditing = (UUID(), normStart)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { textFocused = true }
                            }
                            return
                        }
                        if model.tool == .step {
                            // 步骤序号（规格 B1）：点击落号，编号取现有最大值+1（删除中间号不重复）
                            if hypot(start.x - end.x, start.y - end.y) < 6 {
                                let n = (model.annotations
                                    .filter { $0.tool == .step }
                                    .compactMap { Int($0.text) }
                                    .max() ?? 0) + 1
                                var a = Annotation(tool: .step)
                                a.rect = CGRect(origin: normalize(start), size: .zero)
                                a.text = "\(n)"
                                a.fontSize = model.fontSize
                                a.colorIndex = model.colorIndex
                                a.displaySize = model.imageRect.size
                                model.commit(a)
                            }
                            return
                        }
                        guard let tool = model.tool else { return }
                        // Shift 锁定：形状→正方形/正圆；箭头→45°；画笔→直线
                        if NSEvent.modifierFlags.contains(.shift) {
                            switch tool {
                            case .rect, .ellipse, .highlight:
                                let sq = AnnotationController.squareRect(from: start, to: end)
                                end = CGPoint(x: sq.maxX, y: sq.maxY)
                            case .arrow:
                                end = AnnotationController.snap45(from: start, to: end)
                            case .pen, .smudge:
                                penPath = [normalize(start), normalize(end)]
                            default: break
                            }
                        }
                        let normStart = normalize(start)
                        let normEnd = normalize(end)
                        if tool == .pen || tool == .smudge {
                            var pts = penPath
                            if pts.count < 2 { pts = [normStart, normEnd] }
                            guard pts.count >= 2 else { return }
                            var a = Annotation(tool: tool)
                            a.points = pts
                            let xs = pts.map { $0.x }
                            let ys = pts.map { $0.y }
                            a.rect = CGRect(x: xs.min()!, y: ys.min()!,
                                            width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                            a.colorIndex = model.colorIndex
                            a.lineWidth = model.lineWidth
                            a.displaySize = displaySize
                            model.commit(a)
                            return
                        }
                        let w = abs(normEnd.x - normStart.x)
                        let h = abs(normEnd.y - normStart.y)
                        guard w > 0.004 || h > 0.004 else { return }
                        var a = Annotation(tool: tool)
                        a.rect = CGRect(x: min(normStart.x, normEnd.x), y: min(normStart.y, normEnd.y),
                                        width: w, height: h)
                        a.colorIndex = model.colorIndex
                        a.lineWidth = model.lineWidth
                        a.cornerRadius = tool == .rect ? model.cornerRadius : 0
                        a.blockSize = model.blockSize
                        a.mosaicStyle = model.mosaicStyle
                        a.fillOpacity = model.fillOpacity
                        a.highlightEllipse = model.highlightEllipse
                        a.startPoint = tool == .arrow ? normStart : .zero
                        a.endPoint = tool == .arrow ? normEnd : .zero
                        a.fontSize = tool == .text ? model.fontSize : model.lineWidth * 4
                        a.displaySize = displaySize
                        model.commit(a)
                    }
            )

            toolbar
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14).fill(RubickTheme.darkBackground.opacity(0.97)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.45), lineWidth: 1))
        .shadow(color: Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.35), radius: 18)   // 祖母绿荧光
        .onAppear {
            model.imageRect = imageRect
            NSCursor.crosshair.set()
        }
        .onDisappear { NSCursor.arrow.set() }
        .popover(isPresented: $showBeautify) {
            if let src = beautifySource { BeautifyPopover(sourceImage: src) }
        }
    }

    /// 顶部拖动条：按住拖动移动卡片
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil.and.outline")
                .font(.system(size: 10))
                .foregroundStyle(Color(nsColor: RubickTheme.nsAccentBright(dark: true)))
            Text("标注 · 按住此处拖动")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
            Spacer()
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.4))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { _ in
                    let m = NSEvent.mouseLocation
                    if let off = grabOffset {
                        onMoveTo(m.x - off.x, m.y - off.y)
                    } else if let f = AnnotationController.shared.currentFrame {
                        grabOffset = CGPoint(x: m.x - f.minX, y: m.y - f.minY)
                    }
                }
                .onEnded { _ in grabOffset = nil }
        )
    }

    /// 选中包围盒（视图点坐标；文字/序号零尺寸锚点按内容展开）
    private func selectionBBox(_ a: Annotation, imageRect: CGRect) -> CGRect {
        var r = CGRect(x: a.rect.minX * imageRect.width,
                       y: a.rect.minY * imageRect.height,
                       width: a.rect.width * imageRect.width,
                       height: a.rect.height * imageRect.height)
        if a.tool == .smudge {
            let scale = a.displaySize.width > 0 ? imageRect.width / a.displaySize.width : 1
            let rad = max(a.lineWidth * scale * 2, 4)
            r = r.insetBy(dx: -rad, dy: -rad)
        } else if a.rect.width < 2 || a.rect.height < 2 {
            if a.tool == .text {
                let size = textSize(a.text, fontSize: a.fontSize)
                r = CGRect(x: r.minX, y: r.minY - size.height, width: size.width, height: size.height)
            } else {
                let rad = a.fontSize * 0.75
                r = r.insetBy(dx: -rad, dy: -rad)
            }
        }
        return r.insetBy(dx: -4, dy: -4)
    }

    /// 命中检测：点是否落在已提交的文字上
    private func hitTextAnnotation(at normalized: CGPoint) -> Annotation? {
        let viewPoint = CGPoint(x: normalized.x * displaySize.width,
                                y: normalized.y * displaySize.height)
        for a in model.annotations.reversed() where a.tool == .text {
            let size = textSize(a.text, fontSize: a.fontSize)
            // 渲染时文字画在 origin 上方一个行高（anchor .bottomLeading），命中框必须跟着偏移，
            // 否则点字选不中、点字下方空白反而把字拖走
            let r = CGRect(x: a.rect.origin.x * displaySize.width,
                           y: a.rect.origin.y * displaySize.height - size.height,
                           width: size.width, height: size.height)
            if r.insetBy(dx: -4, dy: -4).contains(viewPoint) {
                return a
            }
        }
        return nil
    }

    private func textSize(_ text: String, fontSize: CGFloat) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(fontSize, 8), weight: .semibold)
        ]
        return (text as NSString).size(withAttributes: attrs)
    }

    private func normalize(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x / max(displaySize.width, 1),
                y: p.y / max(displaySize.height, 1))
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), displaySize.width),
                y: min(max(p.y, 0), displaySize.height))
    }

    private func inProgress() -> Annotation? {
        guard let tool = model.tool, let start = dragStart,
              tool != .pen, tool != .smudge else { return nil }
        var end = dragCurrent ?? start
        if NSEvent.modifierFlags.contains(.shift) {
            switch tool {
            case .rect, .ellipse, .highlight:
                let sq = AnnotationController.squareRect(from: start, to: end)
                end = CGPoint(x: sq.maxX, y: sq.maxY)
            case .arrow:
                end = AnnotationController.snap45(from: start, to: end)
            default: break
            }
        }
        let n1 = normalize(start)
        let n2 = normalize(end)
        var a = Annotation(tool: tool)
        a.rect = CGRect(x: min(n1.x, n2.x), y: min(n1.y, n2.y),
                        width: abs(n2.x - n1.x), height: abs(n2.y - n1.y))
        a.colorIndex = model.colorIndex
        a.lineWidth = model.lineWidth
        a.cornerRadius = tool == .rect ? model.cornerRadius : 0
        a.mosaicStyle = model.mosaicStyle
        a.fillOpacity = model.fillOpacity
        a.highlightEllipse = model.highlightEllipse
        a.startPoint = tool == .arrow ? n1 : .zero
        a.endPoint = tool == .arrow ? n2 : .zero
        a.fontSize = model.lineWidth * 4
        a.displaySize = displaySize
        return a
    }

    private func drawPreview(_ ctx: inout GraphicsContext, _ a: Annotation, imageRect: CGRect) {
        let r = CGRect(x: a.rect.minX * imageRect.width,
                       y: a.rect.minY * imageRect.height,
                       width: a.rect.width * imageRect.width,
                       height: a.rect.height * imageRect.height)
        let color = Color(AnnotationController.palette[a.colorIndex])
        switch a.tool {
        case .rect:
            let rad = a.cornerRadius * (imageRect.width / max(a.displaySize.width, 1))
            if rad > 0.5 {
                ctx.stroke(Path(roundedRect: r, cornerRadius: rad), with: .color(color), lineWidth: a.lineWidth)
            } else {
                ctx.stroke(Path(r), with: .color(color), lineWidth: a.lineWidth)
            }
        case .ellipse:
            ctx.stroke(Path(ellipseIn: r), with: .color(color), lineWidth: a.lineWidth)
        case .arrow:
            let hasDir = (a.startPoint != .zero || a.endPoint != .zero)
            let sPt = hasDir
                ? CGPoint(x: a.startPoint.x * imageRect.width, y: a.startPoint.y * imageRect.height)
                : CGPoint(x: r.minX, y: r.minY)
            let ePt = hasDir
                ? CGPoint(x: a.endPoint.x * imageRect.width, y: a.endPoint.y * imageRect.height)
                : CGPoint(x: r.maxX, y: r.maxY)
            let angle = atan2(ePt.y - sPt.y, ePt.x - sPt.x)
            let totalLen = hypot(ePt.x - sPt.x, ePt.y - sPt.y)
            let headLen = max(totalLen * 0.18, 12)
            let headHalf = headLen * 0.5
            let base = CGPoint(x: ePt.x - cos(angle) * headLen, y: ePt.y - sin(angle) * headLen)
            let perp = angle + .pi / 2
            var p = Path()
            p.move(to: sPt)
            p.addLine(to: base)
            p.move(to: CGPoint(x: base.x + cos(perp) * headHalf, y: base.y + sin(perp) * headHalf))
            p.addLine(to: ePt)
            p.move(to: CGPoint(x: base.x - cos(perp) * headHalf, y: base.y - sin(perp) * headHalf))
            p.addLine(to: ePt)
            ctx.stroke(p, with: .color(color), lineWidth: a.lineWidth)
        case .pen:
            var p = Path()
            let pts = a.points
            if let first = pts.first {
                p.move(to: CGPoint(x: first.x * imageRect.width,
                                   y: first.y * imageRect.height))
                for pt in pts.dropFirst() {
                    p.addLine(to: CGPoint(x: pt.x * imageRect.width,
                                          y: pt.y * imageRect.height))
                }
            }
            ctx.stroke(p, with: .color(color),
                       style: StrokeStyle(lineWidth: a.lineWidth, lineCap: .round, lineJoin: .round))
        case .smudge:
            let radius = AnnotationController.smudgeRadius(for: a, imageSize: imageRect.size)
            var clip = Path()
            for pt in a.points {
                clip.addEllipse(in: CGRect(x: pt.x * imageRect.width - radius,
                                           y: pt.y * imageRect.height - radius,
                                           width: radius * 2, height: radius * 2))
            }
            let box = clip.boundingRect.insetBy(dx: -1, dy: -1)
            // 导出以图像点计 blockSize；预览坐标是缩放后的显示点，需按显示比例换算。
            let previewBlock = max(a.blockSize * imageRect.width / max(image.size.width, 1), 1)
            guard !clip.isEmpty, let tiny = mosaicTiny(for: box, blockSize: previewBlock) else {
                ctx.fill(clip, with: .color(.gray.opacity(0.45)))
                break
            }
            ctx.drawLayer { layer in
                layer.clip(to: clip)
                layer.draw(Image(nsImage: tiny).interpolation(.none), in: box)
            }
        case .text:
            ctx.draw(Text(a.text).font(.system(size: a.fontSize, weight: .semibold)).foregroundStyle(color),
                     at: CGPoint(x: r.minX, y: r.minY), anchor: .bottomLeading)
        case .mosaic:
            switch a.mosaicStyle {
            case 2:
                ctx.fill(Path(r), with: .color(color.opacity(0.85)))
            case 1:
                if let tiny = mosaicTiny(for: r) {
                    ctx.draw(Image(nsImage: tiny).interpolation(.high), in: r)
                } else {
                    ctx.fill(Path(r), with: .color(.gray.opacity(0.45)))
                }
            default:
                if let tiny = mosaicTiny(for: r) {
                    ctx.draw(Image(nsImage: tiny).interpolation(.none), in: r)
                } else {
                    ctx.fill(Path(r), with: .color(.gray.opacity(0.45)))
                }
            }
        case .highlight:
            if a.highlightEllipse {
                ctx.fill(Path(ellipseIn: r), with: .color(color.opacity(a.fillOpacity)))
            } else {
                ctx.fill(Path(r), with: .color(color.opacity(a.fillOpacity)))
            }
        case .step:
            // 白底黑字圆号，数字居中（与展平同语义，无引线）
            let c = CGPoint(x: a.rect.origin.x * imageRect.width,
                            y: a.rect.origin.y * imageRect.height)
            let radius = max(a.fontSize * 0.75, 10)
            let circle = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
            ctx.fill(Path(ellipseIn: circle), with: .color(.white))
            ctx.stroke(Path(ellipseIn: circle), with: .color(.black.opacity(0.8)), lineWidth: 1.2)
            // draw(Text, in:) 贴 rect 左上角 → 估算文字尺寸、把矩形定到圆心实现居中
            //（展平导出已实测校准居中，两侧视觉一致）
            let digits = CGFloat(max(a.text.count, 1))
            let labelW = radius * 1.05 * 0.68 * digits
            let labelH = radius * 1.05 * 1.25
            let labelRect = CGRect(x: circle.midX - labelW / 2, y: circle.midY - labelH / 2,
                                   width: labelW, height: labelH)
            ctx.draw(Text(a.text)
                .font(.system(size: radius * 1.05, weight: .bold))
                .foregroundColor(.black), in: labelRect)
        }
    }

    // MARK: 工具栏（照效果图② 1:1：单行近黑玻璃药丸 + 右下角键帽 + 属性细条 + 提示行）

    private var toolbar: some View {
        VStack(spacing: 7) {
            // 主药丸行（Redesign 稿 1:1）：工具(角标键帽) | 线宽·色板 | 识图·翻译 | 撤销·重做 | 取消·确认
            HStack(spacing: 4) {
                ForEach(visibleTools, id: \.self) { t in
                    toolButton(t)
                }
                divider
                Picker("", selection: $model.lineWidth) {
                    ForEach(RubickSpec.lineWidths.indices, id: \.self) { i in
                        Text(["细", "中", "粗"][i]).tag(RubickSpec.lineWidths[i])
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 88)
                .fixedSize()
                ForEach(0..<AnnotationController.palette.count, id: \.self) { i in
                    colorDot(i)
                }
                divider
                pillAction("text.viewfinder", tag: "ocr", help: "识图当前画面（\(keyDisplay(.ocr))）") {
                    ocrOnComposite()
                }
                pillAction("translate", tag: "translate", help: "识图并翻译（\(keyDisplay(.translate))）") {
                    model.ocrThenTranslate(on: AnnotationController.flatten(image: image, annotations: model.annotations) ?? image)
                }
                divider
                pillAction("arrow.uturn.backward", tag: "undo", help: "撤销 \(keyDisplay(.undo))", enabled: !model.annotations.isEmpty) {
                    model.undo()
                }
                pillAction("arrow.uturn.forward", tag: "redo", help: "重做 \(keyDisplay(.redo))", enabled: !model.redoStack.isEmpty) {
                    model.redo()
                }
                if allowBeautify {
                    pillAction("wand.and.stars", tag: "beautify", help: "截图美化（圆角/阴影/背景）") {
                        model.commitText()
                        beautifySource = AnnotationController.flatten(image: image, annotations: model.annotations) ?? image
                        showBeautify = true
                    }
                }
                divider
                // 取消：灰块 ×；确认：祖母绿块 ✓（Redesign 稿 SECTION 5）
                Button {
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 36, height: 32)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))
                        .foregroundStyle(Color(nsColor: RubickTheme.nsMuted(dark: true)))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredHelp = hovering ? "取消标注（⎋ 先撤当前图形再退出）" : nil
                }
                Button {
                    model.commitText()
                    let flat = AnnotationController.flatten(image: image, annotations: model.annotations) ?? image
                    onConfirm(allowBeautify ? BeautifyRenderer.render(flat, options: BeautifySettings.shared.options) : flat)
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 36, height: 32)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: RubickTheme.nsSolid(dark: true))))
                        .foregroundStyle(Color.black.opacity(0.8))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .onHover { hovering in
                    hoveredHelp = hovering ? "完成标注（↵）" : nil
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: RubickTheme.nsGlassFill(dark: true))))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.2), lineWidth: 1))
            .shadow(color: .black.opacity(0.6), radius: 16, y: 8)
            .shadow(color: Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.15), radius: 10)
            // 工具上下文属性（仅需要参数的工具显示，固定槽位不抖动）
            if toolNeedsContextual {
                HStack(spacing: 8) {
                    contextualControls
                    Spacer()
                    Text(hoveredHelp ?? "")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(nsColor: RubickTheme.nsAccentBright(dark: true)))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.42)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.08), lineWidth: 0.8))
            } else {
                hintLine
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .lineLimit(1)
            }
        }
    }

    /// 圆角/字号/马赛克等参数仅这几类工具需要；其余工具单行即完整（Redesign 稿）
    private var toolNeedsContextual: Bool {
        switch model.tool {
        case .rect, .text, .step, .mosaic, .highlight: return true
        default: return false
        }
    }

    private var hintLine: Text {
        let gray = Color(nsColor: RubickTheme.nsMuted(dark: true))
        let green = Color(nsColor: RubickTheme.nsAccentBright(dark: true))
        if let help = hoveredHelp { return Text(help).foregroundStyle(green) }
        return Text("拖过箭头两端可调整指向").foregroundStyle(gray)
            + Text(" · ").foregroundStyle(gray.opacity(0.6))
            + Text("Esc 先撤当前图形再退出").foregroundStyle(green)
            + Text(" · ").foregroundStyle(gray.opacity(0.6))
            + Text("↵ 确认").foregroundStyle(green)
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.12)).frame(width: 1, height: 22).padding(.horizontal, 4)
    }

    /// 图② 主药丸钮：36×36 圆角 9，无描边；悬停白 8%；激活祖母绿 16% 底 + 内环；右下角键帽
    private func pillButtonFrame(_ active: Bool, hovered: Bool) -> some View {
        RoundedRectangle(cornerRadius: 9)
            .fill(active ? Color(nsColor: RubickTheme.nsSolid(dark: true)).opacity(0.16)
                  : (hovered ? .white.opacity(0.08) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(active ? Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.4) : .clear, lineWidth: 1))
    }

    private func pillAction(_ symbol: String, tag: String, help: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 32, height: 32)
                .background(pillButtonFrame(false, hovered: hoveredButton == tag))
                .foregroundStyle(enabled ? Color(nsColor: RubickTheme.nsTitle(dark: true, alpha: 0.85)) : .white.opacity(0.28))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering in
            hoveredButton = hovering ? tag : (hoveredButton == tag ? nil : hoveredButton)
            hoveredHelp = hovering ? help : nil
        }
    }

    /// 当前工具的属性控件（固定槽位，切换工具只换内容不改变行高/布局）
    @ViewBuilder private var contextualControls: some View {
        switch model.tool {
        case .rect:
            Picker("", selection: $model.cornerRadius) {
                Text("直角").tag(CGFloat(0))
                Text("圆角").tag(CGFloat(8))
                Text("大圆角").tag(CGFloat(16))
            }
            .pickerStyle(.segmented)
            .frame(width: 150)
            .onChange(of: model.cornerRadius) { newValue in
                // 只作用于最后一条标注且它须是矩形：避免切回矩形工具时改到很早之前的旧标注
                if let idx = model.annotations.lastIndex(where: { $0.tool == .rect }),
                   idx == model.annotations.count - 1 {
                    model.checkpoint()
                    var a = model.annotations[idx]
                    a.cornerRadius = newValue
                    model.annotations[idx] = a
                }
            }
        case .text:
            Picker("", selection: $model.fontSize) {
                ForEach(RubickSpec.fontSizes.indices, id: \.self) { i in
                    Text(["小", "中", "大", "特大"][i]).tag(RubickSpec.fontSizes[i])
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 110)
        case .step:
            Picker("", selection: $model.fontSize) {
                ForEach(RubickSpec.fontSizes.indices, id: \.self) { i in
                    Text(["小", "中", "大", "特大"][i]).tag(RubickSpec.fontSizes[i])
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 110)
        case .mosaic:
            Picker("", selection: $model.mosaicStyle) {
                Text("马赛克").tag(0)
                Text("模糊").tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)
        case .highlight:
            Picker("", selection: $model.highlightEllipse) {
                Text("方形").tag(false)
                Text("圆形").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 110)
            Picker("", selection: $model.fillOpacity) {
                Text("浅").tag(CGFloat(0.18))
                Text("中").tag(CGFloat(0.35))
                Text("深").tag(CGFloat(0.55))
            }
            .pickerStyle(.segmented)
            .frame(width: 110)
        case .pen, .smudge:
            Text("拖拽绘制 · Shift 直线")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.45))
        case .arrow, .ellipse:
            Text("拖拽绘制 · Shift 约束")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.45))
        case nil:
            Text("选择上方工具开始标注，或按 ↵ 直接完成")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    /// OCR 识别当前合成画面（含已画标注），避免识别结果包含被马赛克遮住的原文
    private func ocrOnComposite() {
        let composite = AnnotationController.flatten(image: image, annotations: model.annotations) ?? image
        model.runOCR(on: composite)
    }

    /// 工具栏可见工具（序号已按用户决策移除；旧截图里的序号标注仍可渲染）
    private var visibleTools: [Annotation.Tool] {
        [.rect, .ellipse, .arrow, .pen, .text, .mosaic, .highlight, .smudge]
    }

    private func toolButton(_ t: Annotation.Tool) -> some View {
        let active = model.tool == t
        return Button {
            model.tool = active ? nil : t
        } label: {
            Group {
                if t == .text {
                    Text("T")
                        .font(.system(size: 14, weight: .heavy))
                } else if t == .step {
                    // 与落笔样式一致的白底黑字圆号（SF Symbol number.circle 观感差）
                    ZStack {
                        Circle().fill(Color.white)
                        Circle().strokeBorder(Color.black.opacity(0.75), lineWidth: 1)
                        Text("1").font(.system(size: 10, weight: .bold)).foregroundColor(.black)
                    }
                    .frame(width: 16, height: 16)
                } else {
                    Image(systemName: t.symbol)
                        .font(.system(size: 13))
                }
            }
            .frame(width: 32, height: 32)
            .background(pillButtonFrame(active, hovered: hoveredButton == t.symbol))
            .foregroundStyle(active ? Color(nsColor: RubickTheme.nsAccentBright(dark: true)) : Color(nsColor: RubickTheme.nsTitle(dark: true, alpha: 0.85)))
            .overlay(alignment: .bottomTrailing) {
                // 右下角键帽小方块（Redesign 稿 -bottom-1 -right-1 w-3.5 h-3.5）
                if let key = keyForTool(t) {
                    Text(key)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(active ? Color.black.opacity(0.8) : Color.white.opacity(0.55))
                        .frame(width: 14, height: 14)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(active ? Color(nsColor: RubickTheme.nsAccent(dark: true)) : Color(nsColor: RubickTheme.nsGlassFill(dark: true))))
                        .offset(x: 4, y: 4)
                }
            }
            .overlay(alignment: .top) {
                // 悬停 tooltip（稿 -top-8 上方浮层）
                if hoveredButton == t.symbol {
                    Text("\(t.label)（\(keyForTool(t) ?? "点击")）")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: RubickTheme.nsGlassFill(dark: true))))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                        .fixedSize()
                        .offset(y: -26)
                        .zIndex(40)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredButton = hovering ? t.symbol : (hoveredButton == t.symbol ? nil : hoveredButton)
            hoveredHelp = hovering ? "\(t.label)（\(keyForTool(t) ?? "点击")）" : nil
        }
    }

    private func keyForTool(_ t: Annotation.Tool) -> String? {
        let map: [Annotation.Tool: AnnotateKeyConfig.Action] = [
            .rect: .toolRect, .ellipse: .toolEllipse, .arrow: .toolArrow,
            .pen: .toolPen, .text: .toolText,
            .mosaic: .toolMosaic, .highlight: .toolHighlight, .smudge: .toolSmudge
        ]
        guard let a = map[t] else { return nil }
        return keys.keys[a]?.display
    }

    private func colorDot(_ i: Int) -> some View {
        Button {
            model.colorIndex = i
        } label: {
            Circle()
                .fill(Color(AnnotationController.palette[i]))
                .frame(width: 15, height: 15)
                .overlay(Circle().strokeBorder(model.colorIndex == i ? .white : .clear, lineWidth: 1.5))
                .shadow(color: model.colorIndex == i ? Color(AnnotationController.palette[i]).opacity(0.8) : .clear, radius: 3)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredHelp = hovering ? "标注颜色" : nil
        }
    }

    /// 马赛克预览：把区域压成 14×14 小图再放大 → 像素块效果（实时、廉价）
    private func mosaicTiny(for rect: CGRect, blockSize: CGFloat? = nil) -> NSImage? {
        guard rect.width > 2, rect.height > 2 else { return nil }
        let sx = displaySize.width / max(image.size.width, 1)
        let sy = displaySize.height / max(image.size.height, 1)
        let srcTop = CGRect(x: rect.minX / sx,
                            y: rect.minY / sy,
                            width: rect.width / sx,
                            height: rect.height / sy)
        let from = CGRect(x: srcTop.minX,
                          y: image.size.height - srcTop.maxY,
                          width: srcTop.width, height: srcTop.height)
        let cols = blockSize.map { max(Int(rect.width / max($0, 1)), 1) } ?? max(Int(rect.width / 22), 5)
        let rows = blockSize.map { max(Int(rect.height / max($0, 1)), 1) } ?? max(Int(rect.height / 22), 5)
        let out = NSImage(size: NSSize(width: cols, height: rows))
        out.lockFocus()
        image.draw(in: NSRect(x: 0, y: 0, width: cols, height: rows),
                   from: from, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}

// MARK: - 标注编辑器侧面板（OCR 结果 / 翻译，选中文字按 T 翻译，⌘C 复制）

struct EditorSidePanel: View {
    @ObservedObject var model: AnnotateModel

    private var isTranslation: Bool { model.translatedText != nil }
    private var text: String { model.sidePanelText ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isTranslation ? "character.bubble.fill" : "doc.text.viewfinder")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(nsColor: RubickTheme.nsAccentBright(dark: true)))
                Text(isTranslation ? "翻译结果" : "识别文字")
                    .font(.system(size: 13, weight: .bold))
                if isTranslation {
                    Text(TranslationService.shared.engineLabel)
                        .font(.system(size: 9.5))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.14)))
                        .foregroundStyle(Color(nsColor: RubickTheme.nsAccentBright(dark: true)))
                }
                Spacer()
                Button {
                    model.closeSidePanel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.7))
                .help("关闭（⎋）")
            }

            SelectableTextView(text: text) { tv in
                model.panelTextView = tv
            }
            .frame(maxHeight: .infinity)

            Text("选中文字按 T 翻译 · ⌘C 复制")
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.5))

            HStack(spacing: 8) {
                Button {
                    writeTextToPasteboard(text)
                    Toast.shared.show("已复制")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(Color(nsColor: RubickTheme.nsAccent(dark: true)))
                if !isTranslation {
                    Button {
                        model.translateSideSelection()
                    } label: {
                        Label("翻译", systemImage: "character.bubble")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Color(nsColor: RubickTheme.nsAccent(dark: true)))
                }
                Button {
                    HistoryStore.shared.addText(text)
                    Toast.shared.show("已存入历史")
                } label: {
                    Label("存入历史", systemImage: "book.closed")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Color(nsColor: RubickTheme.nsAccent(dark: true)))
                Spacer()
            }
        }
        .padding(12)
        .frame(width: 330)
        .background(RoundedRectangle(cornerRadius: 12).fill(.black.opacity(0.82)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.35), lineWidth: 0.8))
        .shadow(color: Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.2), radius: 10)
    }
}
