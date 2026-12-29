import AppKit
import EasyChatDomain
import SwiftUI

/// 仿微信 macOS 聊天输入区：
/// - 顶部可拖拽调整高度的细分割线（默认 152pt，范围 116~320pt）；
/// - 上半部大面积无边框原生多行输入画布（回车发送，Shift/Option+回车换行，兼容中文输入法选词）；
/// - 左下纯图标工具栏（表情 / 图片 / 视频 / 文件 / 语音）+ 右下圆角矩形「发送」按钮；
/// - 录音态在同高度容器内切换，避免消息列表跳动。
struct MacComposerView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale

    @Bindable var store: AppStore
    @Binding var draftText: String
    let onSendText: () -> Void
    let onPickMedia: (MediaKind) -> Void
    let onStartRecording: () -> Void
    let onStopAndSendRecording: () -> Void

    @State private var composerHeight: CGFloat = 152
    @State private var dragStartHeight: CGFloat?
    @State private var isHoveringResize = false
    @State private var showEmojiPopover = false
    @State private var pendingInsertEmoji: String?

    private static let minHeight: CGFloat = 116
    private static let maxHeight: CGFloat = 320
    private static let emojis = Array("😀😃😄😁😆😅😂🤣😊🙂🙃😉😍🥰😘😋😎🤩🥳😏😌🤔🫡🤗🤭😳🥺😢😭😤😡😱😴🤯😇😬🤝👍👎👏🙌🙏💪👌✌️👋🌹❤️💔💕🎉🎁🎂🍻☕️🌞🌙⭐️🔥💯✅").map(String.init)

    private var hasDraftText: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            resizeHandle

            Group {
                if store.voiceRecorder.isRecording {
                    recordingBody
                } else {
                    standardBody
                }
            }
            .frame(height: composerHeight)
            .frame(maxWidth: .infinity)
        }
        .background(EasyChatTheme.background(scheme))
        .onDisappear {
            if isHoveringResize {
                NSCursor.pop()
                isHoveringResize = false
            }
        }
    }

    // MARK: - 顶部可拖拽调整高度分割线

    private var resizeHandle: some View {
        ZStack {
            EasyChatTheme.outline(scheme)
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 7)
        .offset(y: -3)
        .padding(.bottom, -6)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering && !isHoveringResize {
                NSCursor.resizeUpDown.push()
                isHoveringResize = true
            } else if !hovering && isHoveringResize {
                NSCursor.pop()
                isHoveringResize = false
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if dragStartHeight == nil {
                        dragStartHeight = composerHeight
                    }
                    let base = dragStartHeight ?? composerHeight
                    let proposed = base - value.translation.height
                    composerHeight = min(Self.maxHeight, max(Self.minHeight, proposed))
                }
                .onEnded { _ in
                    dragStartHeight = nil
                }
        )
    }

    // MARK: - 标准输入区（大画布 + 左工具栏 + 右发送按钮）

    private var standardBody: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                MacMessageTextView(
                    text: $draftText,
                    pendingInsertText: $pendingInsertEmoji,
                    isDark: scheme == .dark,
                    onSubmit: {
                        if hasDraftText {
                            onSendText()
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if draftText.isEmpty {
                    Text("输入消息，回车发送，Shift + 回车换行")
                        .font(.system(size: 14))
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.45))
                        .padding(.leading, 18)
                        .padding(.top, 10)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 2) {
                toolButton(systemImage: "face.smiling", label: "表情") {
                    showEmojiPopover.toggle()
                }
                .popover(isPresented: $showEmojiPopover, arrowEdge: .top) {
                    emojiPopoverContent
                }

                toolButton(systemImage: "photo", label: "发送图片") {
                    onPickMedia(.image)
                }

                toolButton(systemImage: "video", label: "发送视频（≤ 200 MB）") {
                    onPickMedia(.video)
                }

                toolButton(systemImage: "folder", label: "发送文件（PDF / Office / MD）") {
                    onPickMedia(.document)
                }

                toolButton(systemImage: "mic", label: "录制语音消息") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    onStartRecording()
                }

                Spacer(minLength: 12)

                Button {
                    onSendText()
                } label: {
                    Text("发送")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(
                            hasDraftText
                                ? EasyChatTheme.onPrimaryContainer(scheme)
                                : EasyChatTheme.textSecondary(scheme).opacity(0.6)
                        )
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .frame(minWidth: 74)
                        .background(
                            hasDraftText
                                ? EasyChatTheme.primaryContainer(scheme)
                                : EasyChatTheme.surface(scheme),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!hasDraftText)
                .accessibilityLabel("发送消息")
                .help("发送消息")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .padding(.top, 4)
        }
    }

    private func toolButton(systemImage: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        MacComposerToolButton(systemImage: systemImage, label: label, action: action)
    }

    private var emojiPopoverContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 34), spacing: 2)], spacing: 2) {
                ForEach(Self.emojis.indices, id: \.self) { idx in
                    let emoji = Self.emojis[idx]
                    Button {
                        pendingInsertEmoji = emoji
                        showEmojiPopover = false
                    } label: {
                        Text(emoji)
                            .font(.system(size: 20))
                            .frame(width: 34, height: 34)
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
        .frame(width: 304, height: 224)
        .background(EasyChatTheme.card(scheme))
    }

    // MARK: - 录音控制区（保持同高避免消息列表跳动）

    private var recordingBody: some View {
        VStack(spacing: 14) {
            Spacer()

            HStack(spacing: 10) {
                Circle()
                    .fill(EasyChatTheme.danger(scheme))
                    .frame(width: 10, height: 10)
                Text("正在录音")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Text(formatMediaDuration(store.voiceRecorder.recordingDuration))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(EasyChatTheme.danger(scheme))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
            .overlay(Capsule().stroke(EasyChatTheme.danger(scheme).opacity(0.4), lineWidth: 1))

            HStack(spacing: 12) {
                Button {
                    store.voiceRecorder.cancelRecording()
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .frame(minWidth: 74)
                        .background(EasyChatTheme.surface(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消录音")

                Button {
                    onStopAndSendRecording()
                } label: {
                    Text("发送")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .frame(minWidth: 74)
                        .background(EasyChatTheme.primaryContainer(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止并发送语音消息")
            }

            Spacer()
        }
        .padding(.horizontal, 16)
    }

    private func formatMediaDuration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return "\(mins):\(String(format: "%02d", secs))"
    }
}

/// 左下角纯图标按钮，悬停时出现柔和圆角底色（贴合微信 macOS 交互质感）。
private struct MacComposerToolButton: View {
    @Environment(\.colorScheme) private var scheme
    let systemImage: String
    let label: LocalizedStringKey
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(
                    isHovered
                        ? EasyChatTheme.textPrimary(scheme)
                        : EasyChatTheme.textSecondary(scheme)
                )
                .frame(width: 32, height: 32)
                .background(
                    isHovered ? EasyChatTheme.surface(scheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

/// 原生 AppKit 无边框多行输入画布（支持回车发送、Shift/Option+回车换行、中文输入法组词安全与光标处插表情）。
private struct MacMessageTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var pendingInsertText: String?
    let isDark: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = ChatNSTextView()
        textView.delegate = context.coordinator
        textView.onSubmit = context.coordinator.submit
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 14, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        applyTheme(to: textView)

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ChatNSTextView else { return }
        textView.onSubmit = context.coordinator.submit
        applyTheme(to: textView)

        if !textView.hasMarkedText() && textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }

        if let insert = pendingInsertText {
            let selected = textView.selectedRange()
            textView.insertText(insert, replacementRange: selected)
            let updated = textView.string
            Task { @MainActor in
                self.pendingInsertText = nil
                if self.text != updated {
                    self.text = updated
                }
            }
            textView.window?.makeFirstResponder(textView)
        }
    }

    private func applyTheme(to textView: ChatNSTextView) {
        let color: NSColor = isDark
            ? NSColor(srgbRed: 0xE5 / 255.0, green: 0xE2 / 255.0, blue: 0xDD / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x19 / 255.0, alpha: 1.0)
        textView.textColor = color
        textView.insertionPointColor = color
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacMessageTextView

        init(_ parent: MacMessageTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        func submit() {
            parent.onSubmit()
        }
    }
}

private final class ChatNSTextView: NSTextView {
    var onSubmit: (() -> Void)?

    override func insertNewline(_ sender: Any?) {
        // 中文输入法组词选字期间绝不拦截或误发
        if hasMarkedText() {
            super.insertNewline(sender)
            return
        }
        let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        if flags.contains(.shift) || flags.contains(.option) || flags.contains(.control) {
            super.insertNewline(sender)
            return
        }
        onSubmit?()
    }
}
