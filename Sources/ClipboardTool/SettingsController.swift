import AppKit
import SwiftUI
import ServiceManagement
import Combine
import Carbon.HIToolbox

// MARK: - 设置窗口

final class SettingsController {
    static let shared = SettingsController()

    private var window: NSWindow?

    private init() {}

    var isVisible: Bool { window?.isVisible ?? false }

    func toggle() {
        // 窗口被别的 App 压在后面时，按快捷键应先拉到最前，而不是误关掉
        if let window, window.isVisible, window.isKeyWindow { close() } else { show() }
    }

    func show() {
        if window == nil {
            let host = NSHostingView(rootView: SettingsView().environmentObject(HistoryStore.shared))
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.hidesOnDeactivate = false
            w.isMovableByWindowBackground = true
            w.title = "拉比克设置"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            w.level = .normal
            w.isOpaque = false
            w.backgroundColor = .clear
            w.minSize = NSSize(width: 940, height: 640)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.contentView = host
            w.center()
            w.setFrameAutosaveName("RubickSettingsWindow")
            w.isReleasedWhenClosed = false
            window = w
            // 关窗即退出录制态：录制器的本地 keyDown 监控会无条件吞键，
            // 不随窗口关闭清理的话整个 App 对键盘"死机"（P0）
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                   queue: .main) { [weak self] _ in
                guard let self = self, self.window === w else { return }
                HotkeyRecorder.shared.stop(notify: false)
                ActivationPolicyKeeper.shared.release("settings")
            }
        }
        ActivationPolicyKeeper.shared.acquire("settings")
        window?.deminiaturize(nil)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func close() {
        HotkeyRecorder.shared.stop(notify: false)   // orderOut 不发 willCloseNotification，录制态在这里兜底清理
        window?.orderOut(nil)
        ActivationPolicyKeeper.shared.release("settings")
    }
}

// MARK: - 快捷键录制器（全局 + 面板内两类）

enum RecorderTarget: Equatable {
    case global(HotkeyManager.Action)
    case panel(PanelKeyConfig.PanelAction)
    case annotate(AnnotateKeyConfig.Action)
}

final class HotkeyRecorder: ObservableObject {
    static let shared = HotkeyRecorder()

    @Published var target: RecorderTarget?
    @Published var errorMessage: String?
    @Published var version = 0

    private var monitor: Any?

    private init() {}

    var isRecording: Bool { target != nil }

    func start(_ t: RecorderTarget) {
        stop(notify: false)
        target = t
        errorMessage = nil
        version += 1
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
            return nil
        }
    }

    func stop(notify: Bool = true) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        target = nil
        errorMessage = nil
        if notify { version += 1 }
    }

    private func fail(_ msg: String) {
        errorMessage = msg
        version += 1
    }

    private func handle(_ event: NSEvent) {
        guard let t = target else { return }
        if event.keyCode == 53 { stop(); return } // ⎋ 取消录制

        let mods = carbonModifiers(event.modifierFlags)
        let keyCode = UInt32(event.keyCode)
        let display = comboDisplay(modifiers: mods, keyCode: event.keyCode, characters: event.charactersIgnoringModifiers)

        switch t {
        case .global(let action):
            recordGlobal(action, event: event, mods: mods, keyCode: keyCode, display: display)
        case .panel(let action):
            recordPanel(action, event: event, mods: mods, keyCode: keyCode, display: display)
        case .annotate(let action):
            recordAnnotate(action, event: event, mods: mods, keyCode: keyCode, display: display)
        }
    }

    // MARK: 全局快捷键校验

    private func recordGlobal(_ action: HotkeyManager.Action, event: NSEvent, mods: UInt32, keyCode: UInt32, display: String) {
        guard mods & UInt32(cmdKey | optionKey | controlKey) != 0 else {
            fail("全局快捷键需包含 ⌘ / ⌥ / ⌃ 修饰键")
            return
        }
        for (other, hk) in HotkeyManager.shared.hotkeys
        where other != action && hk.keyCode == keyCode && hk.modifiers == mods {
            fail("与「\(actionLabel(other))」冲突，请换一个组合")
            return
        }
        // 与面板内快捷键交叉冲突
        for (other, k) in PanelKeyConfig.shared.keys
        where !k.quick && UInt32(k.keyCode) == keyCode && k.mods == mods {
            fail("与面板内「\(PanelKeyConfig.shared.label(other))」冲突，请换一个组合")
            return
        }
        // 系统保留组合
        let reservedKeyCodes: [UInt16] = [UInt16(kVK_ANSI_3), UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5), UInt16(kVK_Tab), UInt16(kVK_Space)]
        let reservedMods: [UInt32] = [
            UInt32(cmdKey | shiftKey), UInt32(cmdKey | shiftKey), UInt32(cmdKey | shiftKey),
            UInt32(cmdKey), UInt32(cmdKey)
        ]
        let reservedNames: [String] = ["系统截图", "系统截图", "系统截图", "系统应用切换器", "Spotlight 搜索"]
        for (i, rc) in reservedKeyCodes.enumerated() where UInt32(rc) == keyCode && reservedMods[i] == mods {
            fail("已被系统占用：\(reservedNames[i])")
            return
        }
        HotkeyManager.shared.update(action, keyCode: keyCode, modifiers: mods, display: display)
        Toast.shared.show("已更新：\(actionLabel(action)) → \(display)")
        stop()
    }

    // MARK: 面板内快捷键校验

    private func recordPanel(_ action: PanelKeyConfig.PanelAction, event: NSEvent, mods: UInt32, keyCode: UInt32, display: String) {
        // 快速选择：必须是 ⌘+数字（1–9）
        if action == .quick {
            guard event.modifierFlags.contains(.command), mods == UInt32(cmdKey),
                  let n = PanelKeyConfig.shared.quickDigit(event), (1...9).contains(n) else {
                fail("需使用 ⌘+数字（1–9）")
                return
            }
            PanelKeyConfig.shared.update(action, keyCode: event.keyCode, mods: mods, display: "⌘1–9", quick: true)
            Toast.shared.show("已更新：\(PanelKeyConfig.shared.label(action)) → ⌘1–9")
            stop()
            return
        }
        for (other, k) in PanelKeyConfig.shared.keys
        where other != action && !k.quick && UInt32(k.keyCode) == keyCode && k.mods == mods {
            fail("与「\(PanelKeyConfig.shared.label(other))」冲突，请换一个")
            return
        }
        for (other, hk) in HotkeyManager.shared.hotkeys
        where hk.keyCode == keyCode && hk.modifiers == mods {
            fail("与「\(actionLabel(other))」冲突，请换一个")
            return
        }
        PanelKeyConfig.shared.update(action, keyCode: event.keyCode, mods: mods, display: display, quick: false)
        Toast.shared.show("已更新：\(PanelKeyConfig.shared.label(action)) → \(display)")
        stop()
    }

    // MARK: 标注编辑器快捷键校验（仅标注编辑器内生效，独立上下文不与其他类交叉冲突）

    private func recordAnnotate(_ action: AnnotateKeyConfig.Action, event: NSEvent, mods: UInt32, keyCode: UInt32, display: String) {
        for (other, k) in AnnotateKeyConfig.shared.keys
        where other != action && k.keyCode == UInt16(keyCode) && k.mods == mods {
            fail("与「\(AnnotateKeyConfig.shared.label(other))」冲突，请换一个")
            return
        }
        AnnotateKeyConfig.shared.update(action, keyCode: UInt16(keyCode), mods: mods, display: display)
        Toast.shared.show("已更新：\(AnnotateKeyConfig.shared.label(action)) → \(display)")
        stop()
    }
}

func actionLabel(_ action: HotkeyManager.Action) -> String {
    switch action {
    case .togglePanel: return "呼出历史面板"
    case .screenshot: return "区域截图"
    case .openSettings: return "打开设置"
    case .dragTranslate: return "划图翻译（选区识别+翻译）"
    case .pinClipboard: return "钉剪贴板贴图（Snipaste F3 式）"
    case .dragOCR: return "划图取字（选区识别→复制）"
    case .longScreenshot: return "长截图（滚动拼接 · ⌘⇧L）"
    case .screenRecord: return "录屏（区域录制 · 导出 GIF/MP4）"
    case .delayedScreenshot: return "延时截图（倒计时后框选）"
    case .pinPassThrough: return "解除贴图鼠标穿透（全部）"
    }
}

// MARK: - 设置视图（Stitch 设计还原：侧边栏 + 品牌头 + 卡片分组）

struct SettingsView: View {
    @EnvironmentObject var store: HistoryStore
    @ObservedObject var recorder = HotkeyRecorder.shared
    @ObservedObject var panelKeys = PanelKeyConfig.shared
    @Environment(\.colorScheme) private var scheme
    @State private var pane: Pane = .overview
    @State private var searchQuery = ""
    @State private var hotkeyScope: HotkeyScope = .global
    @State private var hoveredPane: Pane?
    @State private var autoLaunch = false
    @AppStorage("interaction.haptics") private var hapticsEnabled = true
    @State private var ignorePassword = ClipboardMonitor.shared.ignorePasswordManagers
    @AppStorage("pasteAuto") private var pasteAuto = true
    @AppStorage("panel.form") private var panelForm = "panel"
    @AppStorage("clothesline.autoRetract") private var autoRetract = true
    @AppStorage("keepPanelOpen") private var keepOpen = true
    @State private var limit: Int = HistoryStore.shared.limit
    @State private var trusted = AXIsProcessTrusted()
    @State private var screenAllowed = CaptureController.screenRecordingAllowed()
    @AppStorage("translate.engine") private var translateEngine = "apple"
    @AppStorage("translate.direction") private var translateDirection = "auto"
    @AppStorage("llm.baseURL") private var llmBaseURL = ""
    @AppStorage("llm.model") private var llmModel = ""
    @AppStorage("llm.apiKey") private var llmKey = ""
    @AppStorage("ocr.language") private var ocrLang = "auto"
    @AppStorage("capture.snap") private var snapOn = false
    @AppStorage("capture.snapThreshold") private var snapThreshold: Double = 8
    @AppStorage("capture.mode") private var captureMode = "auto"
    @AppStorage("pin.defaultScale") private var pinScale: Double = 0.7
    @AppStorage("capture.longShot") private var longShot = true
    @AppStorage("capture.delaySeconds") private var delaySeconds = 3
    @AppStorage("panel.rememberPosition") private var rememberPosition = true
    @AppStorage("menuBar.hidden") private var hideMenuBarIcon = false
    @State private var llmTesting = false

    enum Pane: String, CaseIterable {
        case overview = "概览"
        case general = "通用"
        case history = "剪贴板"
        case capture = "截图与贴图"
        case hotkeys = "快捷键"
        case smart = "识别与翻译"
        case about = "关于"

        var icon: String {
            switch self {
            case .overview: return "square.grid.2x2.fill"
            case .general: return "gearshape.fill"
            case .history: return "clipboard.fill"
            case .capture: return "viewfinder"
            case .hotkeys: return "keyboard"
            case .smart: return "text.viewfinder"
            case .about: return "info.circle.fill"
            }
        }

        var subtitle: String {
            switch self {
            case .overview: return "常用入口与运行概况"
            case .general: return "启动、外观、菜单栏与系统权限"
            case .history: return "面板形态、粘贴行为与历史记录"
            case .capture: return "框选、长截图与悬浮贴图"
            case .hotkeys: return "全局、面板与标注编辑器快捷键"
            case .smart: return "OCR、翻译与大模型接口"
            case .about: return "版本信息与项目链接"
            }
        }
    }

    enum HotkeyScope: String, CaseIterable {
        case global = "全局"
        case panel = "面板内"
        case annotate = "标注编辑器"

        var title: String {
            switch self {
            case .global: return "全局快捷键"
            case .panel: return "面板内快捷键"
            case .annotate: return "标注编辑器快捷键"
            }
        }
    }

    private struct NavGroup {
        let title: String
        let panes: [Pane]
    }

    private static let navGroups: [NavGroup] = [
        .init(title: "工作台", panes: [.overview]),
        .init(title: "偏好", panes: [.general, .hotkeys]),
        .init(title: "工具", panes: [.history, .capture, .smart]),
        .init(title: "信息", panes: [.about]),
    ]

    init(initialPane: Pane = .overview) {
        _pane = State(initialValue: initialPane)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            content
        }
        .frame(minWidth: 940, idealWidth: 1040, maxWidth: .infinity,
               minHeight: 620, idealHeight: 700, maxHeight: .infinity)
        .background(rootBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(RubickTheme.hairline(scheme).opacity(0.9), lineWidth: 1))
        .ignoresSafeArea()
        .tint(RubickTheme.primary(scheme))
        .onAppear {
            autoLaunch = SMAppService.mainApp.status == .enabled
            trusted = AXIsProcessTrusted()
            screenAllowed = CaptureController.screenRecordingAllowed()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            trusted = AXIsProcessTrusted()
            screenAllowed = CaptureController.screenRecordingAllowed()
            autoLaunch = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: - 视觉基底与辅助组件

    private var rootBackground: some View {
        ZStack {
            RubickTheme.panelBase(scheme)
            RadialGradient(colors: [RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.10 : 0.06), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 520)
        }
    }

    private var sidebarBackground: some View {
        ZStack {
            RubickTheme.panelSidebar(scheme)
            RadialGradient(colors: [RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.12 : 0.07), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 340)
        }
    }

    private var openSettingsShortcut: String {
        HotkeyManager.shared.hotkeys[.openSettings]?.display ?? "⌥⇧,"
    }

    private var paneBadgeText: String {
        switch pane {
        case .overview: return "运行中"
        case .general: return hideMenuBarIcon ? "菜单栏已隐藏" : "系统就绪"
        case .history: return "\(store.items.count) 条记录"
        case .capture: return HotkeyManager.shared.hotkeys[.screenshot]?.display ?? "⌘⇧A"
        case .hotkeys: return "全部可自定义"
        case .smart: return "本地优先"
        case .about: return "v\(RubickBrand.displayVersion)"
        }
    }

    private func sectionLabel(_ title: String, icon: String, subtitle: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(RubickTheme.primary(scheme))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.14 : 0.10)))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(RubickTheme.onSurface(scheme))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(RubickTheme.muted(scheme))
            }
            Spacer()
        }
        .padding(.horizontal, 2)
    }

    private func settingsGroup<Content: View>(_ title: String, icon: String,
                                              subtitle: String? = nil,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionLabel(title, icon: icon, subtitle: subtitle)
            settingCard { content() }
        }
    }

    private func settingsRow<Control: View>(_ title: String, detail: String? = nil,
                                            icon: String? = nil,
                                            @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RubickTheme.primary(scheme))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.12 : 0.10)))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(RubickTheme.onSurface(scheme))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(RubickTheme.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            control()
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowDivider: some View {
        Divider().opacity(scheme == .dark ? 0.22 : 0.35)
    }

    private func heroBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(RubickTheme.muted(scheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(RubickTheme.surfaceHigh(scheme).opacity(0.85)))
            .overlay(Capsule().strokeBorder(RubickTheme.hairline(scheme).opacity(0.8), lineWidth: 1))
    }

    // MARK: - 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader
            searchBox
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if searchQuery.isEmpty {
                        navGroupsView
                    } else {
                        searchResultsView
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: .infinity, alignment: .top)
            sidebarFooter
        }
        .frame(width: 236)
        .background(sidebarBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.white.opacity(scheme == .dark ? 0.06 : 0.25))
                .frame(width: 1)
        }
    }

    private var brandHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                RubickEmblem(size: 44)
                    .shadow(color: RubickTheme.primary(scheme).opacity(0.38), radius: 14, y: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text("拉比克").font(RubickTheme.brandFont(21, .bold))
                    Text("RUBICK CONTROL")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .kerning(1.3)
                        .foregroundStyle(RubickTheme.muted(scheme).opacity(0.8))
                }
            }
            HStack(spacing: 7) {
                heroBadge("v\(RubickBrand.displayVersion)")
                Text("剪贴板 · 截图 · 识别")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(RubickTheme.muted(scheme).opacity(0.8))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 46)
        .padding(.bottom, 14)
    }

    private var searchBox: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(searchQuery.isEmpty ? RubickTheme.muted(scheme) : RubickTheme.primary(scheme))
            TextField("搜索设置…", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(RubickTheme.onSurface(scheme))
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(RubickTheme.muted(scheme))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(RubickTheme.surfaceHigh(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(RubickTheme.hairline(scheme).opacity(0.55), lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var navGroupsView: some View {
        ForEach(Array(Self.navGroups.enumerated()), id: \.offset) { _, group in
            VStack(alignment: .leading, spacing: 3) {
                Text(group.title)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .kerning(1.0)
                    .foregroundStyle(RubickTheme.muted(scheme).opacity(0.65))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 3)
                ForEach(group.panes, id: \.self) { p in
                    navRow(p)
                }
            }
        }
    }

    private func navRow(_ p: Pane) -> some View {
        let selected = pane == p
        let hovered = hoveredPane == p
        let selectedFill = Color(nsColor: RubickTheme.nsSolid(dark: scheme == .dark,
                                                              alpha: scheme == .dark ? 0.19 : 0.12))
        let selectedBorder = Color(nsColor: RubickTheme.nsAccent(dark: scheme == .dark,
                                                                 alpha: scheme == .dark ? 0.50 : 0.40))
        return Button {
            pane = p
        } label: {
            HStack(spacing: 10) {
                Image(systemName: p.icon)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? RubickTheme.navFeaturedText(scheme) : RubickTheme.muted(scheme))
                    .frame(width: 20)
                Text(p.rawValue)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? RubickTheme.navFeaturedText(scheme) : RubickTheme.onSurface(scheme).opacity(0.92))
                Spacer()
                if selected {
                    Circle()
                        .fill(RubickTheme.primary(scheme))
                        .frame(width: 5, height: 5)
                        .shadow(color: RubickTheme.primary(scheme), radius: 4)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? selectedFill : (hovered
                    ? (scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.035))
                    : Color.clear)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? selectedBorder : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                hoveredPane = p
            } else if hoveredPane == p {
                hoveredPane = nil
            }
        }
    }

    @ViewBuilder
    private var searchResultsView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("搜索结果")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .kerning(1.0)
                .foregroundStyle(RubickTheme.muted(scheme).opacity(0.65))
                .padding(.horizontal, 8)
                .padding(.bottom, 3)
            ForEach(searchResults, id: \.title) { entry in
                Button {
                    pane = entry.pane
                    if let scope = entry.hotkeyScope { hotkeyScope = scope }
                    searchQuery = ""
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: entry.pane.icon)
                            .font(.system(size: 11))
                            .foregroundStyle(RubickTheme.primary(scheme))
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.title)
                                .font(.system(size: 12.5))
                                .foregroundStyle(RubickTheme.onSurface(scheme))
                            Text(entry.pane.rawValue)
                                .font(.system(size: 10))
                                .foregroundStyle(RubickTheme.muted(scheme).opacity(0.7))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if searchResults.isEmpty {
                HStack {
                    Spacer()
                    Text("无匹配设置项")
                        .font(.system(size: 12))
                        .foregroundStyle(RubickTheme.muted(scheme))
                        .padding(.vertical, 14)
                    Spacer()
                }
            }
        }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(RubickTheme.primary(scheme))
                .frame(width: 6, height: 6)
                .shadow(color: RubickTheme.primary(scheme), radius: 3)
            Text("系统就绪")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(RubickTheme.muted(scheme))
            Spacer()
            let v = ProcessInfo.processInfo.operatingSystemVersion
            Text("macOS \(v.majorVersion).\(v.minorVersion)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(RubickTheme.muted(scheme).opacity(0.65))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.06))
                .frame(height: 1)
        }
    }

    // MARK: - 设置搜索索引

    private struct SearchEntry {
        let title: String
        let keywords: String
        let pane: Pane
        var hotkeyScope: HotkeyScope? = nil
    }

    private static let searchIndex: [SearchEntry] = [
        SearchEntry(title: "剪贴板历史", keywords: "历史 列表 上限 条数", pane: .history),
        SearchEntry(title: "面板形态", keywords: "原生 dock 随手夹 形态", pane: .history),
        SearchEntry(title: "取用后自动粘贴", keywords: "粘贴 双击 单击 自动", pane: .history),
        SearchEntry(title: "粘贴后保持面板打开", keywords: "保持 打开 连续", pane: .history),
        SearchEntry(title: "拖入自动出现", keywords: "触发 刘海 拖文件 文件夹 随手夹 托盘", pane: .history),
        SearchEntry(title: "取空自动收起", keywords: "收绳 自动 收起 随手夹 托盘", pane: .history),
        SearchEntry(title: "悬浮托盘", keywords: "随手夹 托盘 悬浮 全宽 长度 宽度", pane: .history),
        SearchEntry(title: "隐藏菜单栏图标", keywords: "菜单栏 状态栏 图标 隐藏 显示 托盘", pane: .general),
        SearchEntry(title: "开机自动启动", keywords: "启动 登录 自启", pane: .general),
        SearchEntry(title: "触觉反馈", keywords: "触觉 震动 haptic", pane: .general),
        SearchEntry(title: "主题外观", keywords: "主题 外观 深色 浅色", pane: .general),
        SearchEntry(title: "忽略密码管理器", keywords: "密码 敏感 内容", pane: .general),
        SearchEntry(title: "屏幕录制权限", keywords: "权限 录制 屏幕", pane: .general),
        SearchEntry(title: "辅助功能权限", keywords: "权限 辅助 粘贴", pane: .general),
        SearchEntry(title: "区域截图", keywords: "截图 框选 ⌘⇧A", pane: .capture),
        SearchEntry(title: "延时截图", keywords: "延时 倒计时 ⌘⌥⇧G", pane: .capture),
        SearchEntry(title: "长截图", keywords: "长截图 滚动 拼接 ⌘⇧L", pane: .capture),
        SearchEntry(title: "智能吸附", keywords: "吸附 snap 窗口", pane: .capture),
        SearchEntry(title: "贴图默认大小", keywords: "贴图 缩放 默认 钉图", pane: .capture),
        SearchEntry(title: "钉图", keywords: "钉图 贴图 钉在桌面", pane: .capture),
        SearchEntry(title: "全局快捷键", keywords: "快捷键 录制 冲突 组合键", pane: .hotkeys, hotkeyScope: .global),
        SearchEntry(title: "标注键位", keywords: "标注 键位 工具", pane: .hotkeys, hotkeyScope: .annotate),
        SearchEntry(title: "面板键位", keywords: "面板 数字键 ⌘1", pane: .hotkeys, hotkeyScope: .panel),
        SearchEntry(title: "识别语言", keywords: "OCR 识别 语言", pane: .smart),
        SearchEntry(title: "翻译引擎", keywords: "翻译 引擎 Apple 大模型", pane: .smart),
        SearchEntry(title: "翻译方向", keywords: "翻译 方向 中英", pane: .smart),
        SearchEntry(title: "大模型接口", keywords: "大模型 LLM 接口 API Key 模型", pane: .smart),
        SearchEntry(title: "版本与帮助", keywords: "版本 关于 帮助 README", pane: .about),
    ]

    private var searchResults: [SearchEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return Self.searchIndex.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.keywords.localizedCaseInsensitiveContains(q)
        }
    }

    // MARK: - 内容区

    private var content: some View {
        VStack(spacing: 0) {
            paneTopBar
            ScrollView {
                paneBody
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30)
                    .padding(.top, 4)
                    .padding(.bottom, 34)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var paneTopBar: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.14 : 0.10))
                Image(systemName: pane.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(RubickTheme.primary(scheme))
            }
            .frame(width: 46, height: 46)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(RubickTheme.primary(scheme).opacity(0.22), lineWidth: 1))

            VStack(alignment: .leading, spacing: 2) {
                Text(pane.rawValue)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(RubickTheme.onSurface(scheme))
                Text(pane.subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(RubickTheme.muted(scheme))
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Circle().fill(RubickTheme.primary(scheme)).frame(width: 6, height: 6)
                Text(paneBadgeText)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(RubickTheme.primary(scheme))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(RubickTheme.primary(scheme).opacity(0.08)))
            .overlay(Capsule().strokeBorder(RubickTheme.primary(scheme).opacity(0.18), lineWidth: 1))
        }
        .padding(.horizontal, 30)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, RubickTheme.primary(scheme).opacity(0.20), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(height: 1)
                .padding(.horizontal, 30)
        }
    }

    @ViewBuilder
    private var paneBody: some View {
        switch pane {
        case .overview: overviewPane
        case .general: generalPane
        case .history: historyPane
        case .capture: capturePane
        case .hotkeys: hotkeysPane
        case .smart: smartPane
        case .about: aboutPane
        }
    }

    private func settingCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(scheme == .dark ? Color.white.opacity(0.04) : Color.white.opacity(0.72))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [RubickTheme.primary(scheme).opacity(0.22),
                                                          RubickTheme.hairline(scheme).opacity(0.8)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: 1)
            )
            .shadow(color: scheme == .dark ? Color.black.opacity(0.16) : Color.black.opacity(0.05),
                    radius: 10, y: 4)
    }

    private var toggleStyle: some ToggleStyle { SettingsRowToggleStyle() }

    // MARK: - 概览

    private var overviewPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            overviewHero
            quickActionsSection
            overviewStatusRow
        }
    }

    private var overviewHero: some View {
        HStack(alignment: .center, spacing: 20) {
            RubickEmblem(size: 88)
                .shadow(color: RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.40 : 0.24),
                        radius: 22, y: 8)
            VStack(alignment: .leading, spacing: 6) {
                Text("拉比克")
                    .font(RubickTheme.brandFont(30, .bold))
                    .foregroundStyle(RubickTheme.onSurface(scheme))
                Text("RUBICK · CLIPBOARD & CAPTURE")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .kerning(1.4)
                    .foregroundStyle(RubickTheme.primary(scheme).opacity(0.85))
                Text("剪贴板、截图、长截图与识别，都收进一个安静的控制台。")
                    .font(.system(size: 13))
                    .foregroundStyle(RubickTheme.muted(scheme))
                HStack(spacing: 8) {
                    heroBadge("v\(RubickBrand.displayVersion)")
                    heroBadge(hideMenuBarIcon ? "菜单栏图标已隐藏" : "菜单栏常驻")
                    heroBadge("本地优先")
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: [RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.16 : 0.10),
                                              RubickTheme.surfaceContainer(scheme)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(LinearGradient(colors: [RubickTheme.primary(scheme).opacity(0.36),
                                                      RubickTheme.hairline(scheme)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing),
                              lineWidth: 1)
        )
        .shadow(color: scheme == .dark ? Color.black.opacity(0.18) : Color.black.opacity(0.06),
                radius: 18, y: 6)
    }

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionLabel("快速入口", icon: "bolt.fill")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 12)], spacing: 12) {
                ForEach(Self.quickActions, id: \.title) { item in
                    Button {
                        runQuickAction(item.action)
                    } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: item.icon)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(RubickTheme.primary(scheme))
                                    .frame(width: 32, height: 32)
                                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.14 : 0.10)))
                                Spacer()
                                Text(HotkeyManager.shared.hotkeys[item.action]?.display ?? "")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(RubickTheme.muted(scheme))
                            }
                            Text(item.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(RubickTheme.onSurface(scheme))
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(RubickTheme.surfaceContainer(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(RubickTheme.hairline(scheme).opacity(0.65), lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private struct QuickAction {
        let title: String
        let icon: String
        let action: HotkeyManager.Action
    }

    private static let quickActions: [QuickAction] = [
        .init(title: "剪贴板历史", icon: "clipboard", action: .togglePanel),
        .init(title: "区域截图", icon: "viewfinder", action: .screenshot),
        .init(title: "长截图", icon: "photo.on.rectangle.angled", action: .longScreenshot),
        .init(title: "划图取字", icon: "text.viewfinder", action: .dragOCR),
        .init(title: "划图翻译", icon: "translate", action: .dragTranslate),
        .init(title: "延时截图", icon: "timer", action: .delayedScreenshot),
    ]

    private func runQuickAction(_ action: HotkeyManager.Action) {
        SettingsController.shared.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            switch action {
            case .togglePanel:
                HistoryPanelController.shared.show(fromHotkey: true)
            case .screenshot:
                CaptureController.shared.captureInteractive()
            case .longScreenshot:
                CaptureController.shared.captureForLong()
            case .dragOCR:
                CaptureController.shared.captureForOCR()
            case .dragTranslate:
                CaptureController.shared.captureForTranslation()
            case .delayedScreenshot:
                CaptureController.shared.captureDelayed()
            default:
                break
            }
        }
    }

    private var overviewStatusRow: some View {
        HStack(spacing: 12) {
            overviewStatusTile(title: "辅助功能",
                               status: trusted ? "已授权" : "待授权",
                               icon: "cursorarrow.rays",
                               tint: trusted ? RubickTheme.primary(scheme) : RubickTheme.warning(scheme))
            overviewStatusTile(title: "屏幕录制",
                               status: screenAllowed ? "已授权" : "待授权",
                               icon: "rectangle.dashed",
                               tint: screenAllowed ? RubickTheme.primary(scheme) : RubickTheme.warning(scheme))
            overviewStatusTile(title: "菜单栏图标",
                               status: hideMenuBarIcon ? "已隐藏" : "显示中",
                               icon: "menubar.rectangle",
                               tint: hideMenuBarIcon ? RubickTheme.muted(scheme) : RubickTheme.primary(scheme))
        }
    }

    private func overviewStatusTile(title: String, status: String, icon: String, tint: Color) -> some View {
        Button {
            pane = .general
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(tint.opacity(scheme == .dark ? 0.14 : 0.10)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(RubickTheme.muted(scheme))
                    Text(status)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(RubickTheme.onSurface(scheme))
                }
                Spacer(minLength: 0)
                Circle().fill(tint).frame(width: 5, height: 5)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(RubickTheme.surfaceContainer(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(RubickTheme.hairline(scheme).opacity(0.55), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 通用

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("菜单栏与启动", icon: "menubar.rectangle") {
                VStack(spacing: 0) {
                    settingsRow("隐藏菜单栏图标",
                                detail: "隐藏后仍可用 \(openSettingsShortcut) 打开设置，或从启动台再次打开拉比克。",
                                icon: "menubar.rectangle") {
                        Toggle("", isOn: $hideMenuBarIcon)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                    rowDivider
                    settingsRow("开机自动启动", detail: "登录后在后台静默运行。", icon: "power") {
                        Toggle("", isOn: $autoLaunch)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                            .onChange(of: autoLaunch) { enabled in
                                do {
                                    if enabled { try SMAppService.mainApp.register() }
                                    else { try SMAppService.mainApp.unregister() }
                                } catch {
                                    autoLaunch = SMAppService.mainApp.status == .enabled
                                    Toast.shared.showFailure("无法更改开机启动：" + error.localizedDescription)
                                }
                            }
                    }
                }
            }
            settingsGroup("外观", icon: "paintbrush") {
                VStack(spacing: 0) {
                    settingsRow("主题外观", detail: "跟随系统或固定浅色 / 深色。", icon: "circle.lefthalf.filled") {
                        RubickSegmented(titles: ["跟随系统", "浅色", "深色"],
                                        selection: Binding(get: {
                                            ["system", "light", "dark"].firstIndex(of: themeBinding.wrappedValue) ?? 0
                                        }, set: { themeBinding.wrappedValue = ["system", "light", "dark"][$0] }))
                            .frame(width: 220)
                    }
                    rowDivider
                    settingsRow("触控板触觉反馈", detail: "展开夹子、移除记录或放入文件时轻触反馈。",
                                icon: "hand.tap") {
                        Toggle("", isOn: $hapticsEnabled)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                }
            }
            settingsGroup("系统权限", icon: "lock.shield") {
                VStack(spacing: 0) {
                    permissionRow("屏幕录制", detail: "用于框选截图、长截图与录屏。",
                                  allowed: screenAllowed, privacy: "Privacy_ScreenCapture",
                                  icon: "rectangle.dashed")
                    rowDivider
                    permissionRow("辅助功能", detail: "用于模拟粘贴与全局快捷键。",
                                  allowed: trusted, privacy: "Privacy_Accessibility",
                                  icon: "cursorarrow.rays")
                }
            }
        }
    }

    private func permissionRow(_ title: String, detail: String, allowed: Bool,
                               privacy: String, icon: String) -> some View {
        settingsRow(title, detail: detail, icon: icon) {
            HStack(spacing: 10) {
                Text(allowed ? "已开启" : "待授权")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(allowed ? RubickTheme.primary(scheme) : RubickTheme.warning(scheme))
                Button("管理") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + privacy) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(RubickTheme.emerald)
            }
        }
    }

    private var themeBinding: Binding<String> {
        Binding(
            get: { UserDefaults.standard.object(forKey: "theme") as? String ?? "system" },
            set: { v in
                UserDefaults.standard.set(v, forKey: "theme")
                if v == "system" { NSApp.appearance = nil } else {
                    NSApp.appearance = NSAppearance(named: v == "dark" ? .darkAqua : .aqua)
                }
            }
        )
    }

    // MARK: - 快捷键

    private var hotkeysPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                RubickSegmented(titles: HotkeyScope.allCases.map(\.rawValue),
                                selection: Binding(get: {
                                    HotkeyScope.allCases.firstIndex(of: hotkeyScope) ?? 0
                                }, set: { hotkeyScope = HotkeyScope.allCases[$0] }))
                    .frame(width: 326)
                Spacer()
                Button("全部恢复默认") {
                    for action in HotkeyManager.Action.allCases {
                        HotkeyManager.shared.reset(action)
                    }
                    for action in PanelKeyConfig.PanelAction.allCases {
                        PanelKeyConfig.shared.reset(action)
                    }
                    for action in AnnotateKeyConfig.Action.allCases {
                        AnnotateKeyConfig.shared.reset(action)
                    }
                    recorder.stop()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(RubickTheme.emerald)
            }

            if let err = recorder.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(RubickTheme.danger(scheme))
                    Text(err)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(RubickTheme.danger(scheme))
                        .lineLimit(2)
                    Spacer()
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(RubickTheme.danger(scheme).opacity(0.6))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 9).fill(RubickTheme.danger(scheme).opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(RubickTheme.danger(scheme).opacity(0.25), lineWidth: 1))
                .contentShape(Rectangle())
                .onTapGesture { recorder.errorMessage = nil }
            }

            settingsGroup(hotkeyScope.title, icon: "keyboard", subtitle: "点击「录制」后按下新组合键") {
                VStack(spacing: 0) {
                    switch hotkeyScope {
                    case .global:
                        ForEach(HotkeyManager.Action.allCases, id: \.rawValue) { action in
                            globalRow(action)
                            rowDivider
                        }
                    case .panel:
                        ForEach(PanelKeyConfig.PanelAction.allCases, id: \.rawValue) { action in
                            panelRow(action)
                            rowDivider
                        }
                    case .annotate:
                        ForEach(AnnotateKeyConfig.Action.allCases, id: \.rawValue) { action in
                            annotateRow(action)
                            rowDivider
                        }
                    }
                }
            }
            Text("快捷键改动会立即生效并自动保存；录制中按 Esc 取消。")
                .font(.system(size: 11.5))
                .foregroundStyle(RubickTheme.muted(scheme))
                .padding(.horizontal, 4)
        }
    }

    private func keyDisplay(_ text: String, recording: Bool) -> some View {
        Text(text)
            .font(.system(size: 12, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(RubickTheme.surfaceHigh(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
                recording ? RubickTheme.primary(scheme) : Color.primary.opacity(0.12), lineWidth: 1))
            .foregroundStyle(recording ? RubickTheme.primary(scheme) : RubickTheme.onSurface(scheme))
    }

    private func globalRow(_ action: HotkeyManager.Action) -> some View {
        let hotkey = HotkeyManager.shared.hotkeys[action]!
        let isRec = recorder.target == .global(action)
        return HStack(spacing: 8) {
            Text(actionLabel(action))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(RubickTheme.onSurface(scheme))
            Spacer()
            keyDisplay(isRec ? "请按下新快捷键…" : hotkey.display, recording: isRec)
            Button(isRec ? "取消" : "录制") {
                if isRec { recorder.stop() } else { recorder.start(.global(action)) }
            }
            .buttonStyle(.bordered).controlSize(.small).tint(RubickTheme.emerald)
            Button("恢复") {
                HotkeyManager.shared.reset(action)
                recorder.stop()
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 7)
    }

    private func panelRow(_ action: PanelKeyConfig.PanelAction) -> some View {
        let key = PanelKeyConfig.shared.keys[action]!
        let isRec = recorder.target == .panel(action)
        return HStack(spacing: 8) {
            Text(PanelKeyConfig.shared.label(action))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(RubickTheme.onSurface(scheme))
            Spacer()
            keyDisplay(isRec ? "请按下新快捷键…" : key.display, recording: isRec)
            Button(isRec ? "取消" : "录制") {
                if isRec { recorder.stop() } else { recorder.start(.panel(action)) }
            }
            .buttonStyle(.bordered).controlSize(.small).tint(RubickTheme.emerald)
            Button("恢复") {
                PanelKeyConfig.shared.reset(action)
                recorder.stop()
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 7)
    }

    private func annotateRow(_ action: AnnotateKeyConfig.Action) -> some View {
        let key = AnnotateKeyConfig.shared.keys[action]!
        let isRec = recorder.target == .annotate(action)
        return HStack(spacing: 8) {
            Text(AnnotateKeyConfig.shared.label(action))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(RubickTheme.onSurface(scheme))
            Spacer()
            keyDisplay(isRec ? "请按下新快捷键…" : key.display, recording: isRec)
            Button(isRec ? "取消" : "录制") {
                if isRec { recorder.stop() } else { recorder.start(.annotate(action)) }
            }
            .buttonStyle(.bordered).controlSize(.small).tint(RubickTheme.emerald)
            Button("恢复") {
                AnnotateKeyConfig.shared.reset(action)
                recorder.stop()
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 7)
    }

    // MARK: 历史

    // MARK: 随手夹 · 悬浮托盘预览

    private enum TrayPreviewKind { case image, file, text, brand }

    private var trayPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RubickEmblem(size: 24)
                Text("随手夹")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(nsColor: RubickTheme.nsTitle(dark: true, alpha: 0.92)))
                Spacer()
            }
            HStack(spacing: 10) {
                trayPreviewCard(.image)
                trayPreviewCard(.file)
                trayPreviewCard(.text)
                trayPreviewCard(.brand)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(nsColor: RubickTheme.nsGlassFill(dark: true))))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color(nsColor: RubickTheme.nsGlassBorder(dark: true)), lineWidth: 1))
    }

    private func trayPreviewCard(_ kind: TrayPreviewKind) -> some View {
        ZStack {
            switch kind {
            case .image:
                VStack(alignment: .leading, spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(RubickTheme.emerald.opacity(0.55)).frame(width: 48, height: 5)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.16)).frame(width: 78, height: 4)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.12)).frame(width: 60, height: 4)
                    RoundedRectangle(cornerRadius: 2).fill(RubickTheme.emerald.opacity(0.25)).frame(width: 70, height: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
            case .file:
                Image(systemName: "doc.fill")
                    .font(.system(size: 27, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
            case .text:
                VStack(alignment: .leading, spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.28)).frame(width: 76, height: 4)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.16)).frame(width: 92, height: 4)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.12)).frame(width: 54, height: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
            case .brand:
                RubickEmblem(size: 34)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 76)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.black.opacity(0.26)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private var canvasSection: some View {
        settingsGroup("随手夹托盘", icon: "menubar.rectangle") {
            VStack(alignment: .leading, spacing: 12) {
                trayPreview
                rowDivider
                settingsRow("取空自动收起", detail: "最后一项被取用或移除后，托盘自动收起。",
                            icon: "arrow.down.right.and.arrow.up.left") {
                    Toggle("", isOn: $autoRetract)
                        .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                }
                rowDivider
                settingsRow("唤起方式", detail: "拖动文件或文件夹时自动出现；\(HotkeyManager.shared.panelShortcutDisplay) 也可呼出。",
                            icon: "keyboard") {
                    Button("改快捷键") {
                        pane = .hotkeys
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(RubickTheme.emerald)
                }
            }
        }
    }

    private var historyPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("面板形态", icon: "rectangle.on.rectangle") {
                VStack(spacing: 0) {
                    settingsRow("显示形态", detail: "原生双栏 / 底部 Dock / 随手夹。",
                                icon: "rectangle.on.rectangle") {
                        RubickSegmented(titles: ["原生", "Dock", "随手夹"],
                                        selection: Binding(get: {
                                            ["panel", "dock", "clothesline"].firstIndex(of: panelForm) ?? 0
                                        }, set: { panelForm = ["panel", "dock", "clothesline"][$0] }))
                            .frame(width: 280)
                            .onChange(of: panelForm) { _ in
                                ClipboardPresentation.apply()
                            }
                    }
                    rowDivider
                    settingsRow("记住面板呼出位置", detail: "仅原生形态生效。",
                                icon: "mappin.and.ellipse") {
                        Toggle("", isOn: $rememberPosition)
                            .disabled(panelForm != "panel")
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                    Text("原生：双栏历史；Dock：底部卡片；随手夹：拖动文件自动出现，\(HotkeyManager.shared.panelShortcutDisplay) 也可呼出。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(RubickTheme.muted(scheme))
                        .padding(.bottom, 10)
                }
            }

            if panelForm == "clothesline" {
                canvasSection
            }

            settingsGroup("取用行为", icon: "hand.tap") {
                VStack(spacing: 0) {
                    settingsRow(panelForm == "panel" ? "双击条目后自动粘贴" : "单击卡片后自动粘贴",
                                detail: "关闭后取用条目仅复制，需手动 ⌘V。",
                                icon: "doc.on.clipboard") {
                        Toggle("", isOn: $pasteAuto)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                    rowDivider
                    settingsRow("粘贴后保持面板打开",
                                detail: panelForm == "clothesline"
                                    ? "随手夹取用后自动收起，拖拽取消时保持展开。"
                                    : "开启后可连续粘贴多条，按 ⎋ 关闭；按住 ⌥ 点击条目可仅复制。",
                                icon: "pin") {
                        Toggle("", isOn: $keepOpen)
                            .disabled(panelForm == "clothesline")
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                }
            }

            settingsGroup("隐私与记录", icon: "lock.shield") {
                VStack(spacing: 0) {
                    settingsRow("忽略密码管理器内容",
                                detail: "识别 1Password 等复制内容的隐私标记，不入历史。",
                                icon: "key.fill") {
                        Toggle("", isOn: $ignorePassword)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                            .onChange(of: ignorePassword) { newValue in
                                ClipboardMonitor.shared.ignorePasswordManagers = newValue
                            }
                    }
                    rowDivider
                    settingsRow("保留记录数", detail: "超出后按时间淘汰最旧条目。",
                                icon: "tray.full") {
                        Picker("", selection: $limit) {
                            Text("50 条").tag(50)
                            Text("100 条").tag(100)
                            Text("200 条").tag(200)
                            Text("500 条").tag(500)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 110)
                        .onChange(of: limit) { newValue in
                            store.limit = newValue
                        }
                    }
                    rowDivider
                    settingsRow("清空剪贴板历史", detail: "当前共 \(store.items.count) 条记录。",
                                icon: "trash") {
                        Button("清空历史…", role: .destructive) {
                            confirmClearHistory()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: 智能识别（v2.0）

    private var smartPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("OCR 识别", icon: "text.viewfinder") {
                VStack(spacing: 0) {
                    settingsRow("识别语言",
                                detail: "OCR 由系统 Vision 引擎在本机完成，离线、免费、无次数限制。",
                                icon: "textformat") {
                        Picker("", selection: $ocrLang) {
                            ForEach(OCRLanguage.allCases, id: \.rawValue) { l in
                                Text(l.label).tag(l.rawValue)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 150)
                    }
                }
            }
            settingsGroup("翻译", icon: "translate") {
                VStack(spacing: 0) {
                    settingsRow("翻译引擎",
                                detail: "Apple 离线翻译免费且不上传；大模型翻译质量更高，需自行配置接口。",
                                icon: "translate") {
                        RubickSegmented(titles: ["Apple 离线", "大模型"],
                                        selection: Binding(get: {
                                            ["apple", "llm"].firstIndex(of: translateEngine) ?? 0
                                        }, set: { translateEngine = ["apple", "llm"][$0] }))
                            .frame(width: 180)
                    }
                    rowDivider
                    settingsRow("翻译方向", detail: "自动识别方向，或固定中英互译。",
                                icon: "arrow.left.arrow.right") {
                        Picker("", selection: $translateDirection) {
                            Text(TranslateDirection.auto.label).tag(TranslateDirection.auto.rawValue)
                            Text(TranslateDirection.zhToEn.label).tag(TranslateDirection.zhToEn.rawValue)
                            Text(TranslateDirection.enToZh.label).tag(TranslateDirection.enToZh.rawValue)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 180)
                    }
                }
            }
            settingsGroup("大模型接口", icon: "cpu", subtitle: "OpenAI 兼容") {
                VStack(alignment: .leading, spacing: 9) {
                    TextField("接口地址（如 https://api.xiaomimimo.com/v1）", text: $llmBaseURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    TextField("模型名（如 mimo-v2.5）", text: $llmModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    SecureField("API Key", text: $llmKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    HStack {
                        Text("Key 仅保存在本机 UserDefaults，不随历史同步。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(RubickTheme.muted(scheme).opacity(0.85))
                        Spacer()
                        Button(llmTesting ? "测试中…" : "测试连接") {
                            testLLM()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(RubickTheme.emerald)
                        .disabled(llmTesting || llmBaseURL.isEmpty || llmModel.isEmpty || llmKey.isEmpty)
                    }
                }
            }
        }
    }

    private var capturePane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("截图", icon: "camera.viewfinder") {
                VStack(spacing: 0) {
                    settingsRow("截图模式", detail: "自动与自绘模式使用拉比克原地标注；系统框选仅主动选择时启用。",
                                icon: "camera.viewfinder") {
                        RubickSegmented(titles: ["自动", "自绘选框", "系统框选"],
                                        selection: Binding(get: {
                                            ["auto", "custom", "system"].firstIndex(of: captureMode) ?? 0
                                        }, set: { captureMode = ["auto", "custom", "system"][$0] }))
                            .frame(width: 220)
                    }
                    rowDivider
                    settingsRow("延时截图", detail: "按下快捷键后延迟截取。",
                                icon: "timer") {
                        RubickSegmented(titles: ["1 秒", "3 秒", "5 秒", "10 秒"],
                                        selection: Binding(get: {
                                            [1, 3, 5, 10].firstIndex(of: delaySeconds) ?? 1
                                        }, set: { delaySeconds = [1, 3, 5, 10][$0] }))
                            .frame(width: 220)
                    }
                    rowDivider
                    settingsRow("窗口吸附", detail: "悬停识别窗口，单击选中窗口范围，也可拖动框选。",
                                icon: "rectangle.and.hand.point.up.left") {
                        Toggle("", isOn: $snapOn)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                    rowDivider
                    settingsRow("吸附阈值", detail: "距离窗口边缘多少 pt 内自动吸附。",
                                icon: "ruler") {
                        HStack(spacing: 10) {
                            Slider(value: $snapThreshold, in: 2...16, step: 1)
                                .frame(width: 180)
                                .disabled(!snapOn)
                                .tint(RubickTheme.emerald)
                            Text("\(Int(snapThreshold)) pt")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(RubickTheme.muted(scheme))
                                .frame(width: 42)
                        }
                    }
                }
            }
            settingsGroup("长截图", icon: "photo.on.rectangle.angled") {
                VStack(spacing: 0) {
                    settingsRow("开启长截图",
                                detail: "⌘⇧L 触发；框选后滚动滚轮拼接，控制条方向按钮可切换自动滚动。",
                                icon: "arrow.up.arrow.down") {
                        Toggle("", isOn: $longShot)
                            .labelsHidden().toggleStyle(.switch).tint(RubickTheme.emerald)
                    }
                }
            }
            settingsGroup("贴图", icon: "pin") {
                VStack(spacing: 0) {
                    settingsRow("贴图默认大小",
                                detail: "钉图按截图原始尺寸的这个比例显示（默认 70%），钉住后可滚轮 / 捏合继续缩放。",
                                icon: "pin") {
                        HStack(spacing: 10) {
                            Slider(value: $pinScale, in: 0.25...2.0, step: 0.05)
                                .frame(width: 180)
                                .tint(RubickTheme.emerald)
                            Text("\(Int(pinScale * 100))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(RubickTheme.muted(scheme))
                                .frame(width: 42)
                        }
                    }
                }
            }
        }
    }

    private func testLLM() {
        llmTesting = true
        let cfg = LLMConfig(baseURL: llmBaseURL, model: llmModel, apiKey: llmKey)
        guard let req = try? TranslationService.llmRequest(config: cfg, systemPrompt: "ping", userText: "ping") else {
            llmTesting = false
            Toast.shared.showFailure("接口地址无效")
            return
        }
        URLSession.shared.dataTask(with: req) { data, _, err in
            DispatchQueue.main.async {
                llmTesting = false
                if err == nil, let data = data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["choices"] != nil {
                    Toast.shared.show("连接成功 · 大模型可用")
                } else {
                    Toast.shared.showFailure("连接失败：\(err?.localizedDescription ?? "响应异常")")
                }
            }
        }.resume()
    }

    // MARK: 关于

    private var aboutPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(spacing: 11) {
                RubickEmblem(size: 96)
                    .shadow(color: RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.40 : 0.24),
                            radius: 22, y: 8)
                Text("拉比克")
                    .font(RubickTheme.brandFont(28, .bold))
                    .foregroundStyle(RubickTheme.onSurface(scheme))
                Text("RUBICK · CLIPBOARD & CAPTURE")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .kerning(1.4)
                    .foregroundStyle(RubickTheme.primary(scheme).opacity(0.85))
                Text("版本 \(RubickBrand.displayVersion)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(RubickTheme.muted(scheme))
                Text("菜单栏常驻的剪贴板历史、截图与识别工具。\n剪贴板历史与设置都保存在本机。")
                    .font(.system(size: 12))
                    .foregroundStyle(RubickTheme.muted(scheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .padding(.horizontal, 20)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(LinearGradient(colors: [RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.14 : 0.09),
                                                  RubickTheme.surfaceContainer(scheme)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(LinearGradient(colors: [RubickTheme.primary(scheme).opacity(0.32),
                                                      RubickTheme.hairline(scheme)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing),
                              lineWidth: 1))

            settingsGroup("项目与帮助", icon: "link") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("使用说明与更新")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(RubickTheme.onSurface(scheme))
                        Text("GitHub · EG-CN/Rubick-ClipboardTool")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(RubickTheme.muted(scheme))
                    }
                    Spacer()
                    if let url = URL(string: "https://github.com/EG-CN/Rubick-ClipboardTool#readme") {
                        Link(destination: url) {
                            Label("打开", systemImage: "arrow.up.right.square")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(RubickTheme.emerald)
                    }
                }
                .padding(.vertical, 4)
            }
            Text("Swift · SwiftUI · AppKit · 本地优先")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(RubickTheme.muted(scheme).opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
        }
    }
}

private struct SettingsRowToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
            Spacer()
            Toggle("", isOn: configuration.$isOn).labelsHidden().toggleStyle(.switch)
        }.frame(minHeight: 32)
    }
}
