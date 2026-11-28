import AppKit
import SwiftUI

// MARK: - Toast 轻提示 v2（语义三态 + 内嵌动作 + 原地更新；非激活、不抢焦点）
// 交互规范：成功/提示/失败三态必须可区分；破坏性操作内嵌「撤销」；进行中任务用 loading 态。

enum ToastKind {
    case success    // ✓ 主色圆点
    case info       // i 中性
    case failure    // ✗ 危险色
    case loading    // 转圈，调用方完成后必须 Toast.shared.hide()
}

struct ToastAction {
    let title: String
    let handler: () -> Void
}

final class Toast {
    static let shared = Toast()

    private var panel: NSPanel?
    private var timer: Timer?
    private var currentAction: ToastAction?
    /// 当前语义态：update() 原地刷新时保留（设计侧裁决：不得回退 .info）
    internal private(set) var currentKind: ToastKind = .success

    private init() {}

    /// duration：结果类提示 1.8s；失败/引导类请用 showImportant（5s，长文案读得完）
    func show(_ text: String, kind: ToastKind = .success, duration: TimeInterval = 1.8,
              action: ToastAction? = nil) {
        // 交互规范第 5 条：动作点击后 Toast 必须隐藏（内部处理，调用方只给裸 handler）
        currentKind = kind
        currentAction = action.map { a in
            ToastAction(title: a.title) { [weak self] in
                a.handler()
                self?.hide()
            }
        }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 34),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            panel = p
        }
        guard let p = panel else { return }
        // 有内嵌动作时必须可点击；纯提示保持鼠标穿透
        p.ignoresMouseEvents = (action == nil)
        let host = NSHostingView(rootView: ToastView(text: text, kind: kind, action: action))
        let size = host.fittingSize
        animate(p, visible: false)
        p.setContentSize(size)
        p.contentView = host
        position(p)
        p.orderFrontRegardless()
        animate(p, visible: true)

        timer?.invalidate()
        if duration > 0 {
            timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
                self?.hide()
            }
        }
    }

    /// 失败/引导类提示：5 秒，保证长文案读得完
    func showImportant(_ text: String) {
        show(text, kind: .info, duration: 5)
    }

    /// 失败提示：5 秒 + 危险态
    func showFailure(_ text: String) {
        show(text, kind: .failure, duration: 5)
    }

    /// 进行中提示（无自动消失）；完成后调用方必须 hide() 或再 show 结果
    func showLoading(_ text: String) {
        show(text, kind: .loading, duration: 0)
    }

    /// 原地更新文本（延时倒计时等）：只换内容，不重置位置与计时器
    func update(_ text: String) {
        guard let p = panel, p.isVisible else { return }
        let host = NSHostingView(rootView: ToastView(text: text, kind: currentKind, action: currentAction))
        let size = host.fittingSize
        p.setContentSize(size)
        p.contentView = host
        position(p)
    }

    /// 立即收起（截图/捕获前调用：Toast 是屏幕浮层，会被全屏截图拍进成图）
    func hide() {
        timer?.invalidate()
        timer = nil
        currentAction = nil
        currentKind = .success
        guard let p = panel, p.isVisible else {
            panel?.orderOut(nil)
            return
        }
        animate(p, visible: false) {
            p.orderOut(nil)
            p.alphaValue = 1
        }
    }

    // MARK: 动画（淡入淡出 + 轻微上浮；reduceMotion 时直切）

    private func animate(_ p: NSPanel, visible: Bool, completion: (() -> Void)? = nil) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduce {
            p.alphaValue = visible ? 1 : 0
            completion?()
            return
        }
        if visible { p.alphaValue = 0 }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = visible ? 1 : 0
        }, completionHandler: {
            completion?()
        })
    }

    private func position(_ p: NSPanel) {
        // 出现在鼠标所在屏（键盘焦点屏在多屏下会提示错位），并钳制在屏内
        guard let screen = screenContaining(NSEvent.mouseLocation) else { return }
        let vis = screen.visibleFrame
        let size = p.frame.size
        let x = max(vis.minX, min(vis.midX - size.width / 2, vis.maxX - size.width))
        let y = max(min(vis.minY + 44, vis.maxY - size.height - 8), vis.minY + 8)
        p.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

struct ToastView: View {
    let text: String
    var kind: ToastKind = .success
    var action: ToastAction? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 7) {
            statusIcon
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(RubickTheme.onSurface(scheme))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
            if let action {
                Text(action.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(RubickTheme.primary(scheme))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(RubickTheme.primary(scheme).opacity(0.14)))
                    .overlay(Capsule().strokeBorder(RubickTheme.primary(scheme).opacity(0.35), lineWidth: 0.8))
                    .contentShape(Capsule())
                    .onTapGesture(perform: action.handler)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: 460)
        .background(RoundedRectangle(cornerRadius: 13).fill(RubickTheme.glassFill(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(RubickTheme.glassBorder(scheme), lineWidth: 0.8))
        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.18), radius: 14, y: 6)
        .rimSignature()
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch kind {
        case .success:
            Circle()
                .fill(RubickTheme.primary(scheme))
                .frame(width: 6, height: 6)
                .shadow(color: RubickTheme.primary(scheme).opacity(0.8), radius: 3)
        case .info:
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(RubickTheme.muted(scheme))
        case .failure:
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(RubickTheme.danger(scheme))
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(width: 12, height: 12)
        }
    }
}
