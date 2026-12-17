import AppKit
import Carbon.HIToolbox

// MARK: - 标注编辑器快捷键（全部可配置，功能清单 12.1.5）
// 仅标注编辑器打开时生效

final class AnnotateKeyConfig: ObservableObject {
    enum Action: String, CaseIterable {
        case confirm, cancel, undo, redo
        case toolRect, toolEllipse, toolArrow, toolPen, toolText, toolMosaic, toolHighlight, toolSmudge
        case ocr, translate
    }

    struct Key {
        var keyCode: UInt16
        var mods: UInt32
        var display: String
    }

    static let shared = AnnotateKeyConfig()

    @Published var keys: [Action: Key] = [:]
    private static let defaults: [Action: Key] = [
        .confirm: Key(keyCode: UInt16(kVK_Return), mods: 0, display: "↵"),
        .cancel: Key(keyCode: UInt16(kVK_Escape), mods: 0, display: "⎋"),
        .undo: Key(keyCode: UInt16(kVK_ANSI_Z), mods: UInt32(cmdKey), display: "⌘Z"),
        .redo: Key(keyCode: UInt16(kVK_ANSI_Z), mods: UInt32(cmdKey | shiftKey), display: "⌘⇧Z"),
        .toolRect: Key(keyCode: UInt16(kVK_ANSI_1), mods: 0, display: "1"),
        .toolEllipse: Key(keyCode: UInt16(kVK_ANSI_2), mods: 0, display: "2"),
        .toolArrow: Key(keyCode: UInt16(kVK_ANSI_3), mods: 0, display: "3"),
        .toolPen: Key(keyCode: UInt16(kVK_ANSI_4), mods: 0, display: "4"),
        .toolText: Key(keyCode: UInt16(kVK_ANSI_5), mods: 0, display: "5"),
        .toolMosaic: Key(keyCode: UInt16(kVK_ANSI_6), mods: 0, display: "6"),
        .toolHighlight: Key(keyCode: UInt16(kVK_ANSI_7), mods: 0, display: "7"),
        .toolSmudge: Key(keyCode: UInt16(kVK_ANSI_9), mods: 0, display: "9"),
        .ocr: Key(keyCode: UInt16(kVK_ANSI_O), mods: 0, display: "O"),
        .translate: Key(keyCode: UInt16(kVK_ANSI_T), mods: 0, display: "T")
    ]

    init() {
        loadDefaults()
    }

    private func loadDefaults() {
        let d = UserDefaults.standard
        for action in Action.allCases { keys[action] = read(d, prefKey(action), Self.defaults[action]!) }
    }

    private func read(_ d: UserDefaults, _ key: String, _ fallback: Key) -> Key {
        guard let dict = d.dictionary(forKey: key) else { return fallback }
        return Key(keyCode: dict["keyCode"] as? UInt16 ?? fallback.keyCode,
                   mods: dict["mods"] as? UInt32 ?? fallback.mods,
                   display: dict["display"] as? String ?? fallback.display)
    }

    func update(_ action: Action, keyCode: UInt16, mods: UInt32, display: String) {
        keys[action] = Key(keyCode: keyCode, mods: mods, display: display)
        UserDefaults.standard.set(["keyCode": keyCode, "mods": mods, "display": display],
                                  forKey: prefKey(action))
    }

    func reset(_ action: Action) {
        update(action, keyCode: defaultKey(action).keyCode, mods: defaultKey(action).mods, display: defaultKey(action).display)
    }

    func defaultKey(_ action: Action) -> Key {
        Self.defaults[action]!
    }

    private func prefKey(_ a: Action) -> String {
        "ak.\(a.rawValue)"
    }

    func matches(_ action: Action, event: NSEvent) -> Bool {
        guard let k = keys[action] else { return false }
        return UInt32(event.keyCode) == UInt32(k.keyCode)
            && carbonModifiers(event.modifierFlags) == k.mods
    }

    func label(_ a: Action) -> String {
        switch a {
        case .confirm: return "确认标注"
        case .cancel: return "取消截图"
        case .undo: return "撤销"
        case .redo: return "重做"
        case .toolRect: return "矩形"
        case .toolEllipse: return "椭圆"
        case .toolArrow: return "箭头"
        case .toolPen: return "画笔"
        case .toolText: return "文字"
        case .toolMosaic: return "马赛克"
        case .toolHighlight: return "高亮"
        case .toolSmudge: return "涂抹打码"
        case .ocr: return "识别图中文字"
        case .translate: return "翻译选中文字"
        }
    }
}
