import SwiftUI
import UIKit

enum ComposerMode {
    case idle, keyboard, voice, emoji, attachments
}

enum ComposerAttachment: String, CaseIterable {
    case photo = "照片", camera = "拍摄", video = "视频", file = "文件"

    var icon: String {
        switch self {
        case .photo: "photo.fill"
        case .camera: "camera.fill"
        case .video: "video.fill"
        case .file: "folder.fill"
        }
    }
}

struct MobileComposer: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSize
    @Binding var mode: ComposerMode
    let store: AppStore
    let conversationID: String
    let pick: (ComposerAttachment) -> Void
    let sendVoice: () -> Void
    @State private var draft = ComposerDraft()

    private var showSend: Bool { (draft.canSend || draft.isComposing) && mode != .voice }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 0) {
                modeButton(.voice, icon: "waveform.circle", label: "切换到语音")
                Group {
                    if mode == .voice {
                        HoldToTalk(store: store, send: sendVoice)
                    } else {
                        MessageEditor(draft: $draft, mode: $mode, send: sendText)
                            .accessibilityLabel("消息")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(scheme == .dark ? EasyChatTheme.surfaceHighest(scheme) : EasyChatTheme.card(scheme),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.vertical, 2)
                modeButton(.emoji, icon: "face.smiling", label: "表情")
                if showSend {
                    Button("发送", action: sendText)
                        .disabled(draft.isComposing)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                        .frame(minWidth: 56, minHeight: 36)
                        .background(EasyChatTheme.primaryContainer(scheme), in: RoundedRectangle(cornerRadius: 7))
                        .opacity(draft.canSend ? 1 : 0.5)
                        .frame(minHeight: 44)
                        .padding(.trailing, 6)
                        .accessibilityLabel("发送消息")
                } else {
                    modeButton(.attachments, icon: "plus.circle", label: "更多功能")
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 3)
            .padding(.vertical, 5)

            if mode == .attachments || mode == .emoji {
                Divider()
                if mode == .attachments {
                    attachmentPanel
                } else {
                    emojiPanel
                }
            }
        }
        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
        .background(EasyChatTheme.surfaceLow(scheme))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: mode)
        .onChange(of: mode) { _, newMode in
            if newMode != .keyboard { dismissKeyboard() }
        }
    }

    private func modeButton(_ target: ComposerMode, icon: String, label: String) -> some View {
        let selected = mode == target
        return Button {
            mode = selected ? .keyboard : target
        } label: {
            Image(systemName: selected ? "keyboard" : icon)
                .font(.system(size: selected ? 22 : 26, weight: .regular))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(store.voiceRecorder.isRecording)
        .accessibilityLabel(selected ? "切换到键盘" : label)
    }

    private var attachmentPanel: some View {
        HStack(spacing: 0) {
            ForEach(ComposerAttachment.allCases, id: \.self) { item in
                Button {
                    mode = .idle
                    pick(item)
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: item.icon)
                            .font(.system(size: 25, weight: .medium))
                            .frame(width: 60, height: 60)
                            .background(scheme == .dark ? EasyChatTheme.surfaceHighest(scheme) : EasyChatTheme.card(scheme),
                                        in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                        Text(item.rawValue)
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 520)
        .padding(.vertical, verticalSize == .compact ? 8 : 22)
    }

    private static let emoji = Array("😀😃😄😁😆😅😂🤣😊🙂🙃😉😍🥰😘😋😎🤩🥳😏😌🤔🫡🤗🤭😳🥺😢😭😤😡😱😴🤯😇😬🤝👍👎👏🙌🙏💪👌✌️👋🌹❤️💔💕🎉🎁🎂🍻☕️🌞🌙⭐️🔥💯✅").map(String.init)

    private var emojiPanel: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 0)], spacing: 0) {
                ForEach(Self.emoji.indices, id: \.self) { index in
                    Button { draft.insert(Self.emoji[index]) } label: {
                        Text(Self.emoji[index]).font(.system(size: 27)).frame(minWidth: 42, minHeight: 44)
                    }
                }
            }
        }
        .frame(height: verticalSize == .compact ? 88 : 176)
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Spacer()
                Button { draft.backspace() } label: {
                    Image(systemName: "delete.left").font(.title3).frame(width: 52, height: 44)
                }
                .disabled(draft.text.isEmpty)
                .accessibilityLabel("删除前一个字符")
            }
            .padding(.horizontal, 8)
            .background(EasyChatTheme.surfaceLow(scheme))
        }
        .buttonStyle(.plain)
    }

    private func sendText() {
        guard draft.canSend else { return }
        let text = draft.text
        draft = ComposerDraft()
        Task {
            guard store.selectedConversationID == conversationID else { return }
            await store.sendText(text)
        }
    }
}

/// 原生多行编辑器保留选区，键盘发送键不打断中文输入法组词。
private struct MessageEditor: UIViewRepresentable {
    @Binding var draft: ComposerDraft
    @Binding var mode: ComposerMode
    let send: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.returnKeyType = .send
        view.enablesReturnKeyAutomatically = true
        view.textContainerInset = UIEdgeInsets(top: 9, left: 6, bottom: 9, right: 6)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let limit = (uiView.font?.lineHeight ?? 21) * 5 + 18
        return CGSize(width: width, height: min(limit, max(40, ceil(height))))
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.markedTextRange == nil && view.text != draft.text {
            view.delegate = nil
            view.text = draft.text
            view.selectedRange = draft.selection
            view.scrollRangeToVisible(draft.selection)
            view.delegate = context.coordinator
        }
        if mode == .keyboard && !view.isFirstResponder {
            Task { @MainActor [weak view] in
                if mode == .keyboard { view?.becomeFirstResponder() }
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MessageEditor
        init(_ parent: MessageEditor) { self.parent = parent }

        func textViewDidBeginEditing(_ view: UITextView) { parent.mode = .keyboard }

        func textViewDidEndEditing(_ view: UITextView) {
            parent.draft.isComposing = false
            if parent.mode == .keyboard { parent.mode = .idle }
        }

        func textViewDidChange(_ view: UITextView) {
            parent.draft = ComposerDraft(text: view.text, selection: view.selectedRange,
                                         isComposing: view.markedTextRange != nil)
        }

        func textViewDidChangeSelection(_ view: UITextView) {
            if view.markedTextRange == nil && view.text == parent.draft.text {
                parent.draft.selection = view.selectedRange
                parent.draft.isComposing = false
            }
        }

        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", view.markedTextRange == nil else { return true }
            parent.send()
            return false
        }
    }
}
