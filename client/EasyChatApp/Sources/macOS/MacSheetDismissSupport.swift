import AppKit
import SwiftUI

extension View {
    /// macOS 预览工作表增强关闭能力：
    /// - 点击预览窗口以外的主窗口区域直接关闭（且静默吞掉事件，避免系统蜂鸣提示音）；
    /// - 按 `Esc`（即使焦点在源码/PDF/网页/视频控件内）或 `⌘W` 关闭当前预览，不误关主窗口；
    /// - 若当前正在展示「另存为」保存面板或删除确认弹窗，自动放行不误关。
    func dismissPreviewSheetOnOutsideClick(onDismiss: @escaping @MainActor () -> Void) -> some View {
        background(MacSheetOutsideClickMonitor(onDismiss: onDismiss))
    }
}

private struct MacSheetOutsideClickMonitor: NSViewRepresentable {
    let onDismiss: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.onAttachWindow = { window in
            context.coordinator.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        context.coordinator.onDismiss = onDismiss
        if let window = nsView.window {
            context.coordinator.attach(to: window)
        }
    }

    static func dismantleNSView(_ nsView: HostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class HostView: NSView {
        var onAttachWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onAttachWindow?(window)
        }
    }

    @MainActor
    final class Coordinator {
        var onDismiss: @MainActor () -> Void
        private weak var sheetWindow: NSWindow?
        private var eventMonitor: Any?

        init(onDismiss: @escaping @MainActor () -> Void) {
            self.onDismiss = onDismiss
        }

        func attach(to window: NSWindow?) {
            guard let window else {
                detach()
                return
            }
            sheetWindow = window
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event: event)
            }
        }

        func detach() {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
                eventMonitor = nil
            }
            sheetWindow = nil
        }

        private func handle(event: NSEvent) -> NSEvent? {
            guard let sheetWindow else { return event }
            // 正在弹出「另存为」面板、确认删除弹窗等模态会话时，绝不拦截或误关预览
            guard sheetWindow.attachedSheet == nil, NSApp.modalWindow == nil else {
                return event
            }

            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                // 点击落在父主窗口（即预览窗口外部区域）时关闭预览并吞掉事件避免蜂鸣
                if let parent = sheetWindow.sheetParent, event.window === parent {
                    onDismiss()
                    return nil
                }
                return event

            case .keyDown:
                guard sheetWindow.isKeyWindow else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let isEscape = event.keyCode == 53 && flags.isEmpty
                let isCommandW = event.keyCode == 13 && flags == .command
                if isEscape || isCommandW {
                    onDismiss()
                    return nil
                }
                return event

            default:
                return event
            }
        }
    }
}
