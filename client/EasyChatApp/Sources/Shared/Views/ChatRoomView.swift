import EasyChatDomain
import SwiftUI
import UniformTypeIdentifiers

/// Stitch「聊天对话」核心视图（支持文本、图片、语音、视频、多格式文档及可展开的本机存储详情）。
public struct ChatRoomView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    let contact: ContactRecord
    var showBackButton: Bool = false
    var onBack: (() -> Void)? = nil

    @State private var draftText: String = ""
    @State private var showStorageDetail = false
    @State private var showFileImporter = false
    @State private var importKind: MediaKind = .document

    public init(
        store: AppStore,
        contact: ContactRecord,
        showBackButton: Bool = false,
        onBack: (() -> Void)? = nil
    ) {
        self.store = store
        self.contact = contact
        self.showBackButton = showBackButton
        self.onBack = onBack
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack(spacing: 10) {
                if showBackButton {
                    Button {
                        onBack?()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                }
                AvatarBadge(name: contact.displayName, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(contact.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Text("端到端加密中转 · 仅存本机")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.sage(scheme))
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showStorageDetail.toggle()
                    }
                } label: {
                    LocalStatusPill("0 B", icon: "checkmark.shield.fill")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(EasyChatTheme.surfaceLow(scheme))

            // 可展开「本机加密存储详情」抽屉
            if showStorageDetail {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("本机加密存储详情 · 服务端留存 0 B", systemImage: "lock.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.sage(scheme))
                        Spacer()
                        Button("管理缓存 →") {
                            store.activeSheet = .storageSettings
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .buttonStyle(.plain)
                    }
                    Text("安全指纹：\(store.safetyFingerprint(with: contact))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Text("对方设备签收后密文立即从服务端销毁，未签收消息最长暂存 48 小时。")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .padding(12)
                .background(EasyChatTheme.sageContainer(scheme).opacity(0.45))
            }

            Divider().overlay(EasyChatTheme.outline(scheme))

            // 消息流
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                            Text("经服务端瞬时中转 · 记录仅加密保存在本机")
                                .font(.caption2)
                        }
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(EasyChatTheme.surface(scheme), in: Capsule())
                        .padding(.vertical, 8)

                        ForEach(store.activeMessages) { message in
                            messageBubble(message)
                                .id(message.msgID)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
                .onChange(of: store.activeMessages.count) { _, _ in
                    if let lastID = store.activeMessages.last?.msgID {
                        withAnimation {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            // 底部快捷附件类型与胶囊输入栏
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        quickAttachChip("图片", icon: "photo", kind: .image)
                        quickAttachChip("视频 ≤200MB", icon: "video", kind: .video)
                        quickAttachChip("PDF/Office/MD", icon: "doc.text", kind: .document)
                    }
                    .padding(.horizontal, 14)
                }

                HStack(spacing: 10) {
                    Button {
                        toggleVoiceRecording()
                    } label: {
                        Image(systemName: store.voiceRecorder.isRecording ? "stop.circle.fill" : "mic.fill")
                            .font(.title3)
                            .foregroundStyle(store.voiceRecorder.isRecording ? EasyChatTheme.danger(scheme) : EasyChatTheme.textSecondary(scheme))
                            .frame(width: 34, height: 34)
                            .background(EasyChatTheme.surface(scheme), in: Circle())
                    }
                    .buttonStyle(.plain)

                    TextField(
                        store.voiceRecorder.isRecording
                            ? "正在录音 \(String(format: "%.1f", store.voiceRecorder.recordingDuration))s，再次点击发送"
                            : "输入端到端加密消息…",
                        text: $draftText
                    )
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(EasyChatTheme.card(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                    .onSubmit { sendDraft() }

                    Button {
                        sendDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(
                                draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? EasyChatTheme.primaryContainer(scheme).opacity(0.4)
                                    : EasyChatTheme.primaryContainer(scheme),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .padding(.top, 8)
            .background(EasyChatTheme.surfaceLow(scheme))
        }
        .background(EasyChatTheme.background(scheme))
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedTypes(for: importKind),
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await handlePickedFile(url: url, kind: importKind) }
        }
    }

    @ViewBuilder
    private func messageBubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.isOutgoing { Spacer(minLength: 48) }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                bubbleBody(message)
                HStack(spacing: 4) {
                    Text(formatTimestamp(message.createdAt))
                        .font(.caption2.monospacedDigit())
                    if message.isOutgoing {
                        Text(deliveryLabel(message.state))
                            .font(.caption2)
                    } else {
                        Text("已存本机")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.sage(scheme))
                    }
                }
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }

            if !message.isOutgoing { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder
    private func bubbleBody(_ message: ChatMessage) -> some View {
        let isOut = message.isOutgoing
        let fg: Color = isOut ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme)
        let bg: Color = isOut ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme)

        switch message.content {
        case .text(let text):
            Text(text)
                .font(.body)
                .foregroundStyle(fg)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))

        case .image(let record):
            Button {
                store.activeSheet = .previewImage(message)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "photo.fill")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.fileName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text("原图已存本地 · \(formatByteSize(record.sizeBytes))")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(fg)
                .padding(12)
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
            }
            .buttonStyle(.plain)

        case .voice(let record):
            Button {
                Task {
                    if let bytes = await store.loadAttachmentBytes(for: record) {
                        store.voiceRecorder.togglePlayback(messageID: message.msgID, data: bytes)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: store.voiceRecorder.playingMessageID == message.msgID ? "pause.fill" : "play.fill")
                    Capsule()
                        .fill(fg.opacity(0.45))
                        .frame(width: 72, height: 6)
                    Text("0:\(String(format: "%02d", max(1, Int((record.durationSeconds ?? 1).rounded()))))")
                        .font(.caption.monospacedDigit())
                }
                .foregroundStyle(fg)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
            }
            .buttonStyle(.plain)

        case .video(let record), .document(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: record.kind == .video ? "video.fill" : "doc.text.fill")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.fileName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text("\(fileExtensionBadge(record.fileName)) · \(formatByteSize(record.sizeBytes)) · 已存本机")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(fg)
                .padding(12)
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
            }
            .buttonStyle(.plain)
        }
    }

    private func quickAttachChip(_ label: String, icon: String, kind: MediaKind) -> some View {
        Button {
            importKind = kind
            showFileImporter = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(label)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(EasyChatTheme.card(scheme), in: Capsule())
            .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func sendDraft() {
        let text = draftText
        draftText = ""
        Task { await store.sendText(text) }
    }

    private func toggleVoiceRecording() {
        if store.voiceRecorder.isRecording {
            if let result = store.voiceRecorder.stopRecording() {
                Task {
                    await store.sendAttachment(
                        data: result.data,
                        fileName: "voice-\(Int(Date().timeIntervalSince1970)).m4a",
                        mimeType: "audio/m4a",
                        kind: .audio,
                        duration: result.duration
                    )
                }
            }
        } else {
            do {
                try store.voiceRecorder.startRecording()
            } catch {
                store.errorBanner = "无法启动录音：\(error.localizedDescription)"
            }
        }
    }

    private func allowedTypes(for kind: MediaKind) -> [UTType] {
        switch kind {
        case .image: return [.image]
        case .video: return [.movie, .video]
        case .audio: return [.audio]
        case .document: return [.pdf, .plainText, .html, .data]
        }
    }

    private func handlePickedFile(url: URL, kind: MediaKind) async {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            store.errorBanner = "读取本地文件失败"
            return
        }
        await store.sendAttachment(
            data: data,
            fileName: url.lastPathComponent,
            mimeType: "application/octet-stream",
            kind: kind
        )
    }

    private func deliveryLabel(_ state: MessageDeliveryState) -> String {
        switch state {
        case .pending: return "等待发送"
        case .sending: return "加密发送中"
        case .relayAccepted: return "已送中转"
        case .delivered: return "对方已存本地"
        case .failed: return "待重试 (Outbox)"
        }
    }

    private func formatTimestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
