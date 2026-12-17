import AppKit
import Carbon.HIToolbox

// MARK: - 全局快捷键管理（Carbon HotKey，全部可配置）
// macOS 14+ 该 API 标记 deprecated（警告可忽略），届时可迁移 CGEventTap / NSEvent。

final class HotkeyManager {
    enum Action: UInt32, CaseIterable {
        case togglePanel = 1
        case screenshot = 2
        case openSettings = 3
        case dragTranslate = 4
        case pinClipboard = 5
        case dragOCR = 6
        case longScreenshot = 7
        case delayedScreenshot = 8
        case screenRecord = 9
        case pinPassThrough = 10
    }

    static let shared = HotkeyManager()

    struct Hotkey {
        var keyCode: UInt32
        var modifiers: UInt32
        var display: String
    }

    private(set) var hotkeys: [Action: Hotkey] = [:]
    var onAction: ((Action) -> Void)?
    var panelShortcutDisplay: String { hotkeys[.togglePanel]?.display ?? "⌘⇧V" }
    func isRegistered(_ action: Action) -> Bool { refs[action] != nil }

    private var refs: [Action: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    private static let defaults: [Action: Hotkey] = [
        .togglePanel: Hotkey(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧V"),
        .screenshot: Hotkey(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧A"),
        .openSettings: Hotkey(keyCode: UInt32(kVK_ANSI_Comma), modifiers: UInt32(optionKey | shiftKey), display: "⌥⇧,"),
        .dragTranslate: Hotkey(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧D"),
        .pinClipboard: Hotkey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧P"),
        .dragOCR: Hotkey(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧X"),
        .longScreenshot: Hotkey(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(cmdKey | shiftKey), display: "⌘⇧L"),
        .screenRecord: Hotkey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | optionKey), display: "⌘⌥R"),
        // 保留文件选择器的「前往文件夹」⌘⇧G，不注册为全局截图键。
        .delayedScreenshot: Hotkey(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(cmdKey | optionKey | shiftKey), display: "⌘⌥⇧G"),
        .pinPassThrough: Hotkey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | optionKey), display: "⌥⌘P")
    ]

    private init() {
        loadDefaults()
        installHandler()
        for (action, hotkey) in hotkeys {
            register(action, hotkey: hotkey)
        }
    }

    // MARK: 持久化（UserDefaults）

    private func loadDefaults() {
        let d = UserDefaults.standard
        for action in Action.allCases { hotkeys[action] = read(d, keyString(action), Self.defaults[action]!) }
        var delayed = hotkeys[.delayedScreenshot]!
        if delayed.keyCode == UInt32(kVK_ANSI_G), delayed.modifiers == UInt32(cmdKey | shiftKey) {
            delayed = Self.defaults[.delayedScreenshot]!
            d.set(["keyCode": delayed.keyCode, "mods": delayed.modifiers, "display": delayed.display], forKey: "hk.delayShot")
        }
        hotkeys[.delayedScreenshot] = delayed
    }

    private func read(_ d: UserDefaults, _ key: String, _ fallback: Hotkey) -> Hotkey {
        guard let dict = d.dictionary(forKey: key) else { return fallback }
        return Hotkey(keyCode: dict["keyCode"] as? UInt32 ?? fallback.keyCode,
                      modifiers: dict["mods"] as? UInt32 ?? fallback.modifiers,
                      display: dict["display"] as? String ?? fallback.display)
    }

    private func keyString(_ a: Action) -> String {
        switch a {
        case .togglePanel: return "hk.panel"
        case .screenshot: return "hk.screenshot"
        case .openSettings: return "hk.settings"
        case .dragTranslate: return "hk.dragTranslate"
        case .pinClipboard: return "hk.pinClipboard"
        case .dragOCR: return "hk.dragOCR"
        case .longScreenshot: return "hk.longShot"
        case .screenRecord: return "hk.screenRecord"
        case .delayedScreenshot: return "hk.delayShot"
        case .pinPassThrough: return "hk.pinPassThrough"
        }
    }

    // MARK: 更新 / 重置

    func update(_ action: Action, keyCode: UInt32, modifiers: UInt32, display: String) {
        if let old = refs[action] {
            UnregisterEventHotKey(old)
            refs.removeValue(forKey: action)
        }
        let hk = Hotkey(keyCode: keyCode, modifiers: modifiers, display: display)
        hotkeys[action] = hk
        if !register(action, hotkey: hk) {
            // 注册失败要可见：否则设置页显示新组合但全局不生效，用户以为功能坏了
            Toast.shared.showImportant("快捷键「\(display)」注册失败，可能与其他应用冲突")
        }
        UserDefaults.standard.set(["keyCode": keyCode, "mods": modifiers, "display": display],
                                  forKey: keyString(action))
    }

    func reset(_ action: Action) {
        let def = Self.defaults[action]!
        update(action, keyCode: def.keyCode, modifiers: def.modifiers, display: def.display)
    }

    // MARK: Carbon 注册

    @discardableResult
    private func register(_ action: Action, hotkey: Hotkey) -> Bool {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(hotkey.keyCode,
                                         hotkey.modifiers,
                                         EventHotKeyID(signature: 0x434C_4950 /* "CLIP" */, id: action.rawValue),
                                         GetApplicationEventTarget(),
                                         0,
                                         &ref)
        if status == noErr, let r = ref {
            refs[action] = r
            return true
        }
        return false
    }

    private func installHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            var hkID = EventHotKeyID()
            let err = GetEventParameter(event,
                                        EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID),
                                        nil,
                                        MemoryLayout<EventHotKeyID>.size,
                                        nil,
                                        &hkID)
            if err == noErr, let action = Action(rawValue: hkID.id) {
                DispatchQueue.main.async {
                    HotkeyManager.shared.onAction?(action)
                }
            }
            return noErr
        }
        var ref: EventHandlerRef?
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, nil, &ref)
        handlerRef = ref
    }
}

// MARK: - 录制辅助（设置页用）

func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.command) { m |= UInt32(cmdKey) }
    if flags.contains(.shift) { m |= UInt32(shiftKey) }
    if flags.contains(.option) { m |= UInt32(optionKey) }
    if flags.contains(.control) { m |= UInt32(controlKey) }
    return m
}

func comboDisplay(modifiers: UInt32, keyCode: UInt16, characters: String?) -> String {
    var s = ""
    if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
    if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
    if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
    if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
    let special: [UInt16: String] = [
        36: "↵", 76: "↵", 53: "⎋", 51: "⌫", 49: "空格",
        123: "←", 124: "→", 125: "↓", 126: "↑"
    ]
    if let sp = special[keyCode] { return s + sp }
    if let ch = characters?.uppercased(), !ch.isEmpty { return s + ch }
    return s + "键\(keyCode)"
}
