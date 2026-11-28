import AppKit

// MARK: - 状态栏自绘下拉菜单（深色玻璃 + 亮色纸墨双态 · 双语分组 · 键盘可导航 · 基础无障碍）

struct StatusMenuEntry {
    enum Style { case normal, featured, destructive, toggle }
    let title: String
    let symbol: String?
    let shortcut: String?
    let style: Style
    var isOn: Bool = true
    var subtitle: String? = nil
    /// 标题旁小徽章（如 OCR）；trailing 右侧弱标签（如 Clean）
    var badge: String? = nil
    var trailing: String? = nil
    let action: (() -> Void)?
}

struct StatusMenuSection {
    let zh: String
    let en: String
    let trailing: String?
    var entries: [StatusMenuEntry]
}

/// 状态栏自绘菜单浮层：非激活面板、玻璃质感、行悬停高亮（含键盘 ↑↓/⏎）、点击执行并关闭。
final class StatusMenuPanelController: NSObject {
    static let shared = StatusMenuPanelController()
    private var panel: NSPanel?
    private var monitors: [Any] = []
    private(set) var isVisible = false
    var sections: [StatusMenuSection] = []
    var footer: (left: String, right: String)?

    private override init() {}

    func toggle(anchor: NSView) {
        if isVisible { close() } else { show(anchor: anchor) }
    }

    func show(anchor: NSView) {
        close()
        let view = StatusMenuView(sections: sections, footer: footer) { [weak self] in self?.close() }
        let size = view.fitSize()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = view
        panel.isReleasedWhenClosed = false
        panel.setFrame(StatusMenuPanelController.frame(for: size, anchor: anchor), display: true)

        self.panel = panel
        panel.orderFrontRegardless()
        isVisible = true

        // 键盘：⎋ 关闭 / ↑↓ 移动光标 / ⏎ 执行（面板可成为 key，本地监听即可）
        let esc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, let v = self.panel?.contentView as? StatusMenuView else { return event }
            switch Int(event.keyCode) {
            case 53: self.close(); return nil
            case 125: v.moveCursor(1); return nil
            case 126: v.moveCursor(-1); return nil
            case 36, 52: v.activateCursor(); return nil
            default: return event
            }
        }
        // 点击面板外关闭（左键/右键都算）
        let outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
        monitors = [esc, outside]
    }

    func close() {
        guard isVisible else { return }
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        panel?.orderOut(nil)
        panel = nil
        isVisible = false
    }

    private static func frame(for size: CGSize, anchor: NSView) -> CGRect {
        let w = size.width, h = size.height
        guard let window = anchor.window, let screen = window.screen ?? NSScreen.main else {
            return CGRect(origin: .zero, size: size)
        }
        let boundsInWindow = anchor.convert(anchor.bounds, to: nil)
        let anchorGlobal = window.convertToScreen(boundsInWindow)
        var x = anchorGlobal.midX - w / 2
        let screenFrame = screen.visibleFrame
        x = min(max(x, screenFrame.minX + 8), screenFrame.maxX - w - 8)
        let y = anchorGlobal.minY - h - 8
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - 自绘菜单视图

final class StatusMenuView: NSView {
    private var sections: [StatusMenuSection]
    private let footer: (left: String, right: String)?
    private var onClose: () -> Void

    private struct Row {
        enum Kind { case header, entry, footer }
        let kind: Kind
        let sectionIndex: Int?
        let entryIndex: Int?
        var height: CGFloat
    }
    private var rows: [Row] = []
    private var hovered: (section: Int, entry: Int)?
    private var tracking: NSTrackingArea?
    private var panelFrame: CGRect { convert(bounds, to: nil) }
    /// 可激活条目的平铺索引（键盘导航用）
    private var flatEntries: [(section: Int, entry: Int)] = []
    private var cursor: Int = 0

    init(sections: [StatusMenuSection], footer: (left: String, right: String)?, onClose: @escaping () -> Void) {
        self.sections = sections
        self.footer = footer
        self.onClose = onClose
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 100))
        rebuildRows()
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func rebuildRows() {
        rows.removeAll()
        flatEntries.removeAll()
        var h: CGFloat = 14
        for (si, section) in sections.enumerated() {
            rows.append(Row(kind: .header, sectionIndex: si, entryIndex: nil, height: 30))
            h += 30
            for (ei, entry) in section.entries.enumerated() {
                let eh: CGFloat = entry.style == .toggle ? 46 : 36
                rows.append(Row(kind: .entry, sectionIndex: si, entryIndex: ei, height: eh))
                flatEntries.append((si, ei))
                h += eh
            }
            h += 6
        }
        if footer != nil { rows.append(Row(kind: .footer, sectionIndex: nil, entryIndex: nil, height: 30)); h += 30 }
        h += 10
        frame.size.height = h
    }

    func fitSize() -> NSSize {
        rebuildRows()
        cursor = flatEntries.isEmpty ? -1 : 0
        syncHoverFromCursor()
        return NSSize(width: 340, height: frame.height)
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // ── 键盘光标 ──

    func moveCursor(_ delta: Int) {
        guard !flatEntries.isEmpty else { return }
        cursor = max(0, min(flatEntries.count - 1, cursor + delta))
        syncHoverFromCursor()
        needsDisplay = true
    }

    func activateCursor() {
        guard flatEntries.indices.contains(cursor) else { return }
        let (si, ei) = flatEntries[cursor]
        activate(section: si, entry: ei)
    }

    private func syncHoverFromCursor() {
        guard flatEntries.indices.contains(cursor) else { hovered = nil; return }
        hovered = flatEntries[cursor]
    }

    // ── 悬停 ──
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        hovered = rowAt(p)
        if let h = hovered,
           let idx = flatEntries.firstIndex(where: { $0.section == h.section && $0.entry == h.entry }) {
            cursor = idx
        }
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        syncHoverFromCursor()
        needsDisplay = true
    }

    private func rowAt(_ p: CGPoint) -> (section: Int, entry: Int)? {
        var y: CGFloat = 0
        for row in rows {
            if p.y >= y, p.y < y + row.height, row.kind == .entry,
               let si = row.sectionIndex, let ei = row.entryIndex {
                return (si, ei)
            }
            y += row.height
        }
        return nil
    }

    // ── 点击 ──
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let target = rowAt(p) else { return }
        activate(section: target.section, entry: target.entry)
    }

    private func activate(section si: Int, entry ei: Int) {
        let entry = sections[si].entries[ei]
        switch entry.style {
        case .toggle:
            sections[si].entries[ei].isOn.toggle()
            let on = sections[si].entries[ei].isOn
            UserDefaults.standard.set(on, forKey: "clothesline.autoRetract")
            needsDisplay = true
            InteractionHaptics.perform(.levelChange)
        default:
            InteractionHaptics.perform(.generic)
            onClose()
            entry.action?()
        }
    }

    // ── 绘制 ──
    override func draw(_ dirtyRect: NSRect) {
        let d = RubickTheme.currentIsDark()
        // 玻璃底 + 双态描边
        RubickTheme.nsGlassFill(dark: d).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
        RubickTheme.glassBorder(d == false ? .light : .dark)
            .withAlphaComponent(d ? 0.1 : 0.12).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 16, yRadius: 16)
        border.lineWidth = 1; border.stroke()
        // 顶部镜面高光：1px 主色渐变（稿 specular rim）
        let rim = NSBezierPath(); rim.move(to: CGPoint(x: 14, y: 0.5)); rim.line(to: CGPoint(x: bounds.width - 14, y: 0.5))
        rim.lineWidth = 1
        NSGradient(colors: [.clear, RubickTheme.nsAccent(dark: d, alpha: 0.35), .clear])?
            .draw(in: CGRect(x: 0, y: 0, width: bounds.width, height: 1.2), angle: 0)
        // 主色环境辉光（稿 shadow 0 0 30px rgba(78,222,163,0.12) → 内侧柔光替代）
        let glow = NSGradient(colors: [RubickTheme.nsAccent(dark: d, alpha: 0.07), .clear])
        glow?.draw(in: CGRect(x: 0, y: 0, width: bounds.width, height: 26), angle: -90)

        var y: CGFloat = 14
        for row in rows {
            switch row.kind {
            case .header:
                if let si = row.sectionIndex {
                    let section = sections[si]
                    // 圆点：捕捉组主色，其余灰（稿 bg-primary/70 与 bg-outline）
                    (si == 0 ? RubickTheme.nsAccent(dark: d, alpha: 0.75)
                             : (d ? NSColor.white.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.22))).setFill()
                    NSBezierPath(ovalIn: CGRect(x: 18, y: y + 11, width: 5.5, height: 5.5)).fill()
                    // 分组头：统一 mono 大写小字（稿 10.5px mono uppercase tracking-wider）
                    let header = (section.zh + " · " + section.en.uppercased()) as NSString
                    let headerAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                        .kern: 1.0,
                        .foregroundColor: RubickTheme.nsMuted(dark: d, alpha: 0.85)
                    ]
                    header.draw(at: CGPoint(x: 29, y: y + 8), withAttributes: headerAttrs)
                    if let trailing = section.trailing {
                        let attrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                            .foregroundColor: si == 0
                                ? (d ? NSColor.white.withAlphaComponent(0.35) : NSColor.black.withAlphaComponent(0.32))
                                : RubickTheme.nsAccent(dark: d, alpha: 0.8)
                        ]
                        let t = trailing as NSString
                        t.draw(at: CGPoint(x: bounds.width - 20 - t.size(withAttributes: attrs).width, y: y + 8), withAttributes: attrs)
                    }
                }
            case .entry:
                if let si = row.sectionIndex, let ei = row.entryIndex {
                    let entry = sections[si].entries[ei]
                    let isHovered = hovered?.section == si && hovered?.entry == ei
                    let rowRect = CGRect(x: 10, y: y + 2, width: bounds.width - 20, height: row.height - 4)
                    // 背景
                    switch entry.style {
                    case .featured:
                        RubickTheme.nsSolid(dark: d, alpha: isHovered ? 0.32 : 0.22).setFill()
                        NSBezierPath(roundedRect: rowRect, xRadius: 9, yRadius: 9).fill()
                        RubickTheme.nsAccent(dark: d, alpha: 0.5).setStroke()
                        NSBezierPath(roundedRect: rowRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9).stroke()
                    case .destructive:
                        if isHovered {
                            RubickTheme.nsDanger(dark: d, alpha: 0.12).setFill()
                            NSBezierPath(roundedRect: rowRect, xRadius: 9, yRadius: 9).fill()
                        }
                    default:
                        if isHovered {
                            (d ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.06)).setFill()
                            NSBezierPath(roundedRect: rowRect, xRadius: 9, yRadius: 9).fill()
                        }
                    }
                    // 图标：featured 走主色色块+深色符号（稿 w-5 h-5 bg-primary），其余裸图标
                    if let symbol = entry.symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: entry.title) {
                        let config = NSImage.SymbolConfiguration(pointSize: entry.style == .featured ? 11 : 15, weight: .medium)
                        let sized = img.withSymbolConfiguration(config) ?? img
                        let size = sized.size
                        if entry.style == .featured {
                            let chip = CGRect(x: 18, y: y + row.height / 2 - 9, width: 18, height: 18)
                            RubickTheme.nsSolid(dark: d).setFill()
                            NSBezierPath(roundedRect: chip, xRadius: 5, yRadius: 5).fill()
                            let tinted = NSImage(size: sized.size, flipped: false) { rect in
                                sized.draw(in: rect)
                                NSColor(calibratedRed: 0.0, green: 0.22, blue: 0.14, alpha: 1).set()
                                rect.fill(using: .sourceAtop)
                                return true
                            }
                            let ratio = min(12 / size.width, 12 / size.height)
                            tinted.draw(in: CGRect(x: chip.midX - size.width * ratio / 2, y: chip.midY - size.height * ratio / 2,
                                                   width: size.width * ratio, height: size.height * ratio))
                        } else {
                            let tint: NSColor
                            switch entry.style {
                            case .destructive: tint = RubickTheme.nsDanger(dark: d)
                            default: tint = d ? NSColor.white.withAlphaComponent(0.65) : NSColor.black.withAlphaComponent(0.6)
                            }
                            let ratio = min(16 / size.width, 16 / size.height)
                            let w = size.width * ratio, h = size.height * ratio
                            let tinted = NSImage(size: sized.size, flipped: false) { rect in
                                sized.draw(in: rect)
                                tint.set()
                                rect.fill(using: .sourceAtop)
                                return true
                            }
                            tinted.draw(in: CGRect(x: 19, y: y + row.height / 2 - h / 2, width: w, height: h))
                        }
                    }
                    // 标题
                    let titleColor: NSColor
                    switch entry.style {
                    case .featured: titleColor = RubickTheme.nsAccentBright(dark: d)
                    case .destructive: titleColor = RubickTheme.nsDanger(dark: d)
                    default: titleColor = RubickTheme.nsTitle(dark: d, alpha: 0.92)
                    }
                    let titleAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
                        .foregroundColor: titleColor
                    ]
                    let titleText = entry.title as NSString
                    titleText.draw(at: CGPoint(x: 44, y: y + row.height / 2 - 8), withAttributes: titleAttrs)
                    // 标题旁小徽章（稿 OCR chip：primary/10 底 + primary/20 边）
                    if let badge = entry.badge {
                        let badgeAttrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                            .kern: 0.5,
                            .foregroundColor: RubickTheme.nsAccentBright(dark: d, alpha: 0.85)
                        ]
                        let bSize = (badge as NSString).size(withAttributes: badgeAttrs)
                        let chipX = 44 + titleText.size(withAttributes: titleAttrs).width + 6
                        let chipRect = CGRect(x: chipX, y: y + row.height / 2 - 7, width: bSize.width + 8, height: 14)
                        RubickTheme.nsAccent(dark: d, alpha: 0.1).setFill()
                        NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4).fill()
                        RubickTheme.nsAccent(dark: d, alpha: 0.2).setStroke()
                        NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4).lineWidth = 0.8
                        NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4).stroke()
                        (badge as NSString).draw(at: CGPoint(x: chipRect.minX + 4, y: y + row.height / 2 - 7 + 2.5), withAttributes: badgeAttrs)
                    }
                    if let subtitle = entry.subtitle {
                        (subtitle as NSString).draw(at: CGPoint(x: 44, y: y + row.height / 2 + 6), withAttributes: [
                            .font: NSFont.systemFont(ofSize: 10.5),
                            .foregroundColor: RubickTheme.nsMuted(dark: d)
                        ])
                    }
                    // 快捷键（右对齐 mono，稿 kbd 弱翡翠色）
                    if let shortcut = entry.shortcut, entry.style != .toggle {
                        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: RubickTheme.nsAccent(dark: d, alpha: 0.5)]
                        let size = (shortcut as NSString).size(withAttributes: attrs)
                        (shortcut as NSString).draw(at: CGPoint(x: bounds.width - 24 - size.width, y: y + row.height / 2 - size.height / 2), withAttributes: attrs)
                    }
                    // 右侧弱标签（稿 Clean：error/60 mono）
                    if let trailing = entry.trailing {
                        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                                                                    .foregroundColor: entry.style == .destructive
                                                                        ? RubickTheme.nsDanger(dark: d, alpha: 0.55)
                                                                        : (d ? NSColor.white.withAlphaComponent(0.35) : NSColor.black.withAlphaComponent(0.38))]
                        let size = (trailing as NSString).size(withAttributes: attrs)
                        (trailing as NSString).draw(at: CGPoint(x: bounds.width - 24 - size.width, y: y + row.height / 2 - size.height / 2), withAttributes: attrs)
                    }
                    // 开关（toggle 行）
                    if entry.style == .toggle {
                        let on = entry.isOn
                        let track = CGRect(x: bounds.width - 54, y: y + row.height / 2 - 10, width: 36, height: 20)
                        let trackPath = NSBezierPath(roundedRect: track, xRadius: 10, yRadius: 10)
                        (on ? RubickTheme.nsSolid(dark: d)
                            : (d ? NSColor.white.withAlphaComponent(0.15) : NSColor.black.withAlphaComponent(0.12))).setFill()
                        trackPath.fill()
                        let knobX = on ? track.maxX - 22 : track.minX + 2
                        NSColor.white.setFill()
                        NSBezierPath(ovalIn: CGRect(x: knobX, y: track.minY + 2, width: 16, height: 16)).fill()
                    }
                }
            case .footer:
                if let footer {
                    RubickTheme.nsTitle(dark: d, alpha: 0.12).setStroke()
                    let line = NSBezierPath(); line.move(to: CGPoint(x: 14, y: y + 2)); line.line(to: CGPoint(x: bounds.width - 14, y: y + 2)); line.lineWidth = 0.5; line.stroke()
                    // 稿：绿点 + 弱色版本号 + 弱色系统名
                    RubickTheme.nsAccent(dark: d).setFill()
                    NSBezierPath(ovalIn: CGRect(x: 18, y: y + 15, width: 5.5, height: 5.5)).fill()
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: RubickTheme.nsMuted(dark: d, alpha: 0.9)]
                    (footer.left as NSString).draw(at: CGPoint(x: 29, y: y + 12), withAttributes: attrs)
                    let rAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: RubickTheme.nsMuted(dark: d, alpha: 0.7)]
                    let r = footer.right as NSString
                    r.draw(at: CGPoint(x: bounds.width - 18 - r.size(withAttributes: rAttrs).width, y: y + 12), withAttributes: rAttrs)
                }
            }
            y += row.height
        }
    }

    // ── 基础无障碍：每个条目暴露为可访问元素（VoiceOver 可朗读与激活）──

    private func entryRect(si: Int, ei: Int) -> NSRect {
        var y: CGFloat = 0
        for row in rows {
            if row.kind == .entry, row.sectionIndex == si, row.entryIndex == ei {
                return CGRect(x: 0, y: y, width: bounds.width, height: row.height)
            }
            y += row.height
        }
        return .zero
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        var children: [Any] = []
        for (si, section) in sections.enumerated() {
            for (ei, entry) in section.entries.enumerated() {
                let role: NSAccessibility.Role = entry.style == .toggle ? .checkBox : .button
                var label = entry.title
                if entry.style == .toggle { label += entry.isOn ? "，已开启" : "，已关闭" }
                if let sc = entry.shortcut { label += "，\(sc)" }
                let el = NSAccessibilityElement.element(withRole: role,
                                                        label: label,
                                                        frame: entryRect(si: si, ei: ei),
                                                        parent: self)
                children.append(el)
            }
        }
        return children
    }
}
