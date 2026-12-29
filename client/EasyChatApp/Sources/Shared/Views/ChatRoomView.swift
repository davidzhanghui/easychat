import EasyChatDomain
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import AVFoundation
import PhotosUI
import UIKit
#else
import AppKit
#endif

/// Stitch「聊天对话」核心视图（非对称气泡、多柱语音波形、媒体卡片底栏、多行输入、失败重试、录音独立控制条）。
public struct ChatRoomView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let contact: ContactRecord
    var showBackButton: Bool = false
    var isDesktop: Bool = false
    var onBack: (() -> Void)? = nil

    #if os(macOS)
    @State private var draftText: String = ""
    @FocusState private var isInputFocused: Bool
    #endif
    @State private var showStorageDetail = false
    @State private var copiedFingerprint = false
    @State private var showFileImporter = false
    @State private var importKind: MediaKind = .document
    @State private var pendingDeleteMessage: ChatMessage?
    #if os(iOS)
    @State private var mode: ComposerMode = .idle
    @State private var showCamera = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var showVideoPicker = false
    #endif

    public init(
        store: AppStore,
        contact: ContactRecord,
        showBackButton: Bool = false,
        isDesktop: Bool = false,
        onBack: (() -> Void)? = nil
    ) {
        self.store = store
        self.contact = contact
        self.showBackButton = showBackButton
        self.isDesktop = isDesktop
        self.onBack = onBack
    }

    #if os(macOS)
    private var hasDraftText: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #endif

    public var body: some View {
        VStack(spacing: 0) {
            roomHeader

            if showStorageDetail {
                storageDetailDrawer
            }

            Divider().overlay(EasyChatTheme.outline(scheme))

            messageStream

            Divider().overlay(EasyChatTheme.outline(scheme))

            #if os(iOS)
            MobileComposer(mode: $mode, store: store, conversationID: contact.mailboxID,
                           pick: pickAttachment, sendVoice: stopAndSendVoiceRecording)
            #else
            composerArea
            #endif
        }
        .background(EasyChatTheme.background(scheme))
        #if os(iOS)
        .ignoresSafeArea(.keyboard, edges: mode == .attachments || mode == .emoji ? .bottom : [])
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedTypes(for: importKind),
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await handlePickedFile(url: url, kind: importKind) }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCamera) {
            ChatCamera(captured: handleCapture)
                .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItem,
            matching: .images,
            photoLibrary: .shared()
        )
        .photosPicker(
            isPresented: $showVideoPicker,
            selection: $selectedVideoItem,
            matching: .videos,
            photoLibrary: .shared()
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task { await handlePickedPhotoItem(newItem) }
        }
        .onChange(of: selectedVideoItem) { _, newItem in
            guard let newItem else { return }
            Task { await handlePickedVideoItem(newItem) }
        }
        #endif
        .alert("删除这条本地记录？", isPresented: Binding(
            get: { pendingDeleteMessage != nil },
            set: { if !$0 { pendingDeleteMessage = nil } }
        ), presenting: pendingDeleteMessage) { msg in
            Button("取消", role: .cancel) { pendingDeleteMessage = nil }
            Button("永久删除", role: .destructive) {
                let id = msg.msgID
                pendingDeleteMessage = nil
                Task { await store.deleteLocalMessage(msgID: id) }
            }
        } message: { _ in
            Text("仅从本机加密库永久移除该消息及对应附件，服务端无副本，删除后无法恢复。")
        }
    }

    // MARK: - 顶栏与可展开加密详情抽屉

    private var roomHeader: some View {
        HStack(spacing: 10) {
            if showBackButton {
                CircleIconButton(systemImage: "chevron.left", label: "返回会话列表") {
                    onBack?()
                }
            }
            AvatarBadge(name: contact.displayName, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 5) {
                    Circle()
                        .fill(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.5))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(store.nodeStatus.isReachable ? "端到端加密 · 仅存本机" : "离线 · 仅存本机")
                        .font(.caption2)
                        .foregroundStyle(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.textSecondary(scheme))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)

            if !isDesktop {
                CircleIconButton(
                    systemImage: scheme == .dark ? "sun.max.fill" : "moon.fill",
                    label: scheme == .dark ? "切换浅色模式" : "切换深色模式"
                ) {
                    store.toggleColorScheme(current: scheme)
                }
            }

            Button {
                let toggle = { showStorageDetail.toggle() }
                if reduceMotion { toggle() } else { withAnimation(.easeOut(duration: 0.18), toggle) }
            } label: {
                LocalStatusPill(
                    showStorageDetail ? "收起详情" : "云端 0 B",
                    icon: "checkmark.shield.fill",
                    compact: true
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showStorageDetail ? "收起本机加密存储详情" : "查看本机加密存储详情与安全指纹")
            .help("查看与该联系人的安全指纹和零留存说明")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(EasyChatTheme.surfaceLow(scheme))
    }

    private var storageDetailDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("本机加密存储详情 · 服务端留存 0 B", systemImage: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                Spacer()
                Button("管理缓存 →") {
                    store.activeSheet = .storageSettings
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(EasyChatTheme.primary(scheme))
                .buttonStyle(.plain)
            }

            let fp = store.safetyFingerprint(with: contact)
            HStack(spacing: 8) {
                Text("安全指纹：\(fp)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .textSelection(.enabled)
                Spacer()
                Button {
                    copyTextToPasteboard(fp)
                    copiedFingerprint = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedFingerprint = false
                    }
                } label: {
                    Text(copiedFingerprint ? "已复制" : "复制指纹")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(EasyChatTheme.card(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text("对方设备签收后密文立即从服务端销毁，未签收消息最长暂存 48 小时。")
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(EasyChatTheme.sageContainer(scheme).opacity(scheme == .dark ? 0.42 : 0.45))
    }

    // MARK: - 消息流

    private var messageStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if store.activeMessages.isEmpty {
                        VStack(spacing: 10) {
                            HStack(spacing: 5) {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                Text("端到端加密 · 签收后服务端不留存")
                                    .font(.caption2)
                            }
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(EasyChatTheme.surface(scheme), in: Capsule())
                            .padding(.top, 20)

                            Text("向「\(contact.displayName)」发送第一条加密消息吧")
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .padding(.top, 6)
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        // 会话顶部仅保留一次温和的隐私提示，不打断中间阅读流
                        HStack(spacing: 5) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                            Text("端到端加密 · 签收后服务端不留存")
                                .font(.caption2)
                        }
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(EasyChatTheme.surface(scheme), in: Capsule())
                        .overlay(Capsule().stroke(EasyChatTheme.outline(scheme).opacity(0.6), lineWidth: 0.75))
                        .padding(.top, 12)
                        .padding(.bottom, 4)

                        let messages = store.activeMessages
                        ForEach(Array(messages.enumerated()), id: \.element.msgID) { idx, message in
                            let prev = idx > 0 ? messages[idx - 1] : nil
                            let showDatePill = shouldShowDateDivider(current: message, previous: prev)
                            let topGap: CGFloat = {
                                if idx == 0 { return 4 }
                                if showDatePill { return 14 }
                                return (prev?.isOutgoing == message.isOutgoing) ? 6 : 12
                            }()

                            if showDatePill {
                                Text(EasyChatTimeFormat.roomHeaderDate(message.createdAt))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(EasyChatTheme.surface(scheme).opacity(0.85), in: Capsule())
                                    .padding(.top, idx == 0 ? 6 : 16)
                                    .padding(.bottom, 6)
                            }

                            messageBubble(message)
                                .padding(.top, topGap)
                                .id(message.msgID)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .top)
                .contentShape(Rectangle())
                #if os(macOS)
                .onTapGesture { isInputFocused = false }
                #endif
            }
            #if os(iOS)
            .simultaneousGesture(TapGesture().onEnded {
                if mode != .voice { mode = .idle }
            })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                if mode != .idle, let id = store.activeMessages.last?.msgID {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
            #endif
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.activeMessages.count) { _, _ in
                if let lastID = store.activeMessages.last?.msgID {
                    if reduceMotion {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func shouldShowDateDivider(current: ChatMessage, previous: ChatMessage?) -> Bool {
        guard let previous else { return true }
        return current.createdAt.timeIntervalSince(previous.createdAt) > 10 * 60
            || !Calendar.current.isDate(current.createdAt, inSameDayAs: previous.createdAt)
    }

    // MARK: - 底部输入栏（支持多行输入 + 独立录音控制条 + 桌面格式提示）

    #if os(macOS)
    private var composerArea: some View {
        VStack(spacing: 6) {
            if store.voiceRecorder.isRecording {
                recordingControlBar
            } else {
                standardComposerBar
            }

            if isDesktop && !store.voiceRecorder.isRecording {
                Text("支持：图片 · 视频 (≤200 MB) · PDF · PPT · Excel · Word · TXT · HTML · Markdown")
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(EasyChatTheme.surfaceLow(scheme))
    }

    private var recordingControlBar: some View {
        HStack(spacing: 10) {
            Button {
                store.voiceRecorder.cancelRecording()
            } label: {
                Text("取消")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消录音")

            HStack(spacing: 8) {
                Circle()
                    .fill(EasyChatTheme.danger(scheme))
                    .frame(width: 9, height: 9)
                Text("正在录音")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                Text(formatMediaDuration(store.voiceRecorder.recordingDuration))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(EasyChatTheme.danger(scheme))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(EasyChatTheme.card(scheme), in: Capsule())
            .overlay(Capsule().stroke(EasyChatTheme.danger(scheme).opacity(0.45), lineWidth: 1))

            Button {
                stopAndSendVoiceRecording()
            } label: {
                Label("发送", systemImage: "arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("停止并发送语音消息")
        }
    }

    private var standardComposerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            CircleIconButton(
                systemImage: "mic.fill",
                label: "录制语音消息"
            ) {
                isInputFocused = false
                dismissKeyboard()
                startVoiceRecording()
            }

            TextField(
                "输入端到端加密消息（回车发送）…",
                text: $draftText,
                axis: .vertical
            )
            .focused($isInputFocused)
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(1...5)
            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
            )
            .onSubmit {
                if hasDraftText {
                    sendDraft()
                } else {
                    isInputFocused = false
                    dismissKeyboard()
                }
            }

            ZStack {
                Circle()
                    .fill(EasyChatTheme.surface(scheme))
                    .frame(width: 34, height: 34)
                Menu {
                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        importKind = .image
                        showFileImporter = true
                    } label: {
                        Label("发送图片", systemImage: "photo")
                    }

                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        importKind = .video
                        showFileImporter = true
                    } label: {
                        Label("发送视频（≤ 200 MB）", systemImage: "video")
                    }

                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        importKind = .document
                        showFileImporter = true
                    } label: {
                        Label("发送文件（PDF / Office / MD）", systemImage: "doc.text")
                    }
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .frame(width: 34, height: 34)
            }
            .accessibilityLabel("添加图片、视频或文档附件")
            .help("发送图片、视频或文档")

            Button {
                sendDraft()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(hasDraftText ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textSecondary(scheme))
                    .frame(width: 36, height: 36)
                    .background(
                        hasDraftText ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surfaceHigh(scheme),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(!hasDraftText)
            .accessibilityLabel("发送消息")
            .help("发送消息")
        }
    }

    #endif

    // MARK: - 气泡渲染

    @ViewBuilder
    private func messageBubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.isOutgoing { Spacer(minLength: 48) }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                bubbleBody(message)
                    .contextMenu {
                        if case .text(let text) = message.content {
                            Button {
                                copyTextToPasteboard(text)
                                store.statusBanner = "已复制文本内容"
                            } label: {
                                Label("复制文本", systemImage: "doc.on.doc")
                            }
                        }
                        if message.isOutgoing && message.state == .failed, case .text = message.content {
                            Button {
                                Task { await store.retryFailedTextMessage(message) }
                            } label: {
                                Label("重新发送", systemImage: "arrow.clockwise")
                            }
                        }
                        Button(role: .destructive) {
                            pendingDeleteMessage = message
                        } label: {
                            Label("删除本地记录", systemImage: "trash")
                        }
                    }

                HStack(spacing: 6) {
                    Text(EasyChatTimeFormat.hhmm(message.createdAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))

                    if message.isOutgoing {
                        if message.state == .failed {
                            Text("发送失败")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(EasyChatTheme.danger(scheme))
                            if case .text = message.content {
                                Button {
                                    Task { await store.retryFailedTextMessage(message) }
                                } label: {
                                    Label("重试", systemImage: "arrow.clockwise")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(EasyChatTheme.dangerContainer(scheme), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("重试发送失败的消息")
                            }
                        } else {
                            Text("· \(deliveryLabel(message.state))")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(
                                    message.state == .delivered || message.state == .relayAccepted
                                        ? EasyChatTheme.sage(scheme)
                                        : EasyChatTheme.textSecondary(scheme)
                                )
                        }
                    }
                }
            }

            if !message.isOutgoing { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder
    private func bubbleBody(_ message: ChatMessage) -> some View {
        let isOut = message.isOutgoing
        let fg: Color = isOut ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme)
        let bg: Color = isOut ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme)
        let shape = EasyChatTheme.bubbleShape(isOutgoing: isOut)

        switch message.content {
        case .text(let text):
            Text(text)
                .font(.body)
                .lineSpacing(3)
                .foregroundStyle(fg)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bg, in: shape)

        case .image(let record):
            Button {
                store.activeSheet = .previewImage(message)
            } label: {
                ImageMessageBubble(store: store, record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("图片 \(record.fileName)，\(formatByteSize(record.sizeBytes))，轻点查看大图")

        case .voice(let record):
            let isPlaying = (store.voiceRecorder.playingMessageID == message.msgID)
            Button {
                Task {
                    if let bytes = await store.loadAttachmentBytes(for: record) {
                        store.voiceRecorder.togglePlayback(messageID: message.msgID, data: bytes)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 16)
                    VoiceWaveformView(
                        color: fg,
                        isPlaying: isPlaying,
                        reduceMotion: reduceMotion
                    )
                    Text(formatMediaDuration(record.durationSeconds ?? 1))
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(fg)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bg, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isPlaying ? "暂停" : "播放")语音消息，时长 \(formatMediaDuration(record.durationSeconds ?? 1))")

        case .video(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                VideoMessageBubble(store: store, record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("视频 \(record.fileName)，\(formatByteSize(record.sizeBytes))，轻点播放")

        case .document(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                DocumentMessageBubble(record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文件 \(record.fileName)，\(formatByteSize(record.sizeBytes))，轻点预览")
        }
    }

    // MARK: - 交互动作

    #if os(macOS)
    private func sendDraft() {
        let text = draftText
        draftText = ""
        Task { await store.sendText(text) }
    }

    private func startVoiceRecording() {
        do {
            try store.voiceRecorder.startRecording()
        } catch {
            store.errorBanner = "无法启动录音：\(error.localizedDescription)"
        }
    }

    #endif

    private func stopAndSendVoiceRecording() {
        if let result = store.voiceRecorder.stopRecording() {
            Task {
                guard store.selectedConversationID == contact.mailboxID else { return }
                await store.sendAttachment(
                    data: result.data,
                    fileName: "voice-\(Int(Date().timeIntervalSince1970)).m4a",
                    mimeType: "audio/m4a",
                    kind: .audio,
                    duration: result.duration
                )
            }
        } else {
            store.errorBanner = "录音中断或无法读取，请重新录制。"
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
        guard store.selectedConversationID == contact.mailboxID else { return }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        let utType = UTType(filenameExtension: url.pathExtension)
        let resolvedKind: MediaKind
        if kind == .document, let utType {
            if utType.conforms(to: .image) {
                resolvedKind = .image
            } else if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                resolvedKind = .video
            } else if utType.conforms(to: .audio) {
                resolvedKind = .audio
            } else {
                resolvedKind = .document
            }
        } else {
            resolvedKind = kind
        }
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        await store.sendAttachment(
            fileURL: url,
            fileName: url.lastPathComponent,
            mimeType: mimeType,
            kind: resolvedKind
        )
    }

    #if os(iOS)
    private func pickAttachment(_ item: ComposerAttachment) {
        switch item {
        case .photo: showPhotoPicker = true
        case .video: showVideoPicker = true
        case .file:
            importKind = .document
            showFileImporter = true
        case .camera:
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                store.errorBanner = "当前设备无法使用相机"
                return
            }
            Task {
                guard await AVCaptureDevice.requestAccess(for: .video) else {
                    store.errorBanner = "请在系统设置中允许轻聊使用相机。"
                    return
                }
                if store.selectedConversationID == contact.mailboxID { showCamera = true }
            }
        }
    }

    private func handleCapture(image: UIImage?, movieURL: URL?) {
        if let movieURL {
            do {
                let movie = try PickedMovieFile.copy(from: movieURL)
                Task { await sendPickedMovie(movie) }
            } catch MediaQuotaError.quotaExceeded {
                store.errorBanner = "视频超出上限（最大 \(formatByteSize(MediaKind.video.maxAllowedBytes))）"
            } catch {
                store.errorBanner = "读取拍摄视频失败：\(error.localizedDescription)"
            }
        } else if let data = image?.jpegData(compressionQuality: 0.92) {
            Task {
                guard store.selectedConversationID == contact.mailboxID else { return }
                await store.sendAttachment(data: data, fileName: "IMG-\(Int(Date().timeIntervalSince1970)).jpg",
                                           mimeType: "image/jpeg", kind: .image)
            }
        } else {
            store.errorBanner = "无法读取拍摄内容"
        }
    }

    private func handlePickedPhotoItem(_ item: PhotosPickerItem) async {
        defer { selectedPhotoItem = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                store.errorBanner = "读取相册图片失败"
                return
            }
            guard store.selectedConversationID == contact.mailboxID else { return }
            let contentType = item.supportedContentTypes.first
            let ext: String
            let mimeType: String
            if let contentType {
                if contentType.conforms(to: .png) {
                    ext = "png"
                    mimeType = "image/png"
                } else if contentType.conforms(to: .heic) {
                    ext = "heic"
                    mimeType = "image/heic"
                } else if contentType.conforms(to: .gif) {
                    ext = "gif"
                    mimeType = "image/gif"
                } else if contentType.conforms(to: .webP) {
                    ext = "webp"
                    mimeType = "image/webp"
                } else {
                    ext = contentType.preferredFilenameExtension ?? "jpg"
                    mimeType = contentType.preferredMIMEType ?? "image/jpeg"
                }
            } else {
                ext = "jpg"
                mimeType = "image/jpeg"
            }
            let fileName = "IMG-\(Int(Date().timeIntervalSince1970)).\(ext)"
            await store.sendAttachment(
                data: data,
                fileName: fileName,
                mimeType: mimeType,
                kind: .image
            )
        } catch {
            store.errorBanner = "读取相册图片失败：\(error.localizedDescription)"
        }
    }

    private func handlePickedVideoItem(_ item: PhotosPickerItem) async {
        defer { selectedVideoItem = nil }
        do {
            guard let movie = try await item.loadTransferable(type: PickedMovieFile.self) else {
                store.errorBanner = "读取相册视频失败"
                return
            }
            await sendPickedMovie(movie)
        } catch MediaQuotaError.quotaExceeded {
            store.errorBanner = "视频超出上限（最大 \(formatByteSize(MediaKind.video.maxAllowedBytes))）"
        } catch {
            store.errorBanner = "读取相册视频失败：\(error.localizedDescription)"
        }
    }

    private func sendPickedMovie(_ movie: PickedMovieFile) async {
        defer { try? FileManager.default.removeItem(at: movie.url) }

        guard store.selectedConversationID == contact.mailboxID else { return }
        let ext = movie.url.pathExtension.isEmpty ? "mov" : movie.url.pathExtension.lowercased()
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/quicktime"
        let fileName = "VID-\(Int(Date().timeIntervalSince1970)).\(ext)"
        await store.sendAttachment(
            fileURL: movie.url,
            fileName: fileName,
            mimeType: mimeType,
            kind: .video
        )
    }
    #endif

    private func deliveryLabel(_ state: MessageDeliveryState) -> String {
        switch state {
        case .pending, .sending: return "发送中…"
        case .relayAccepted: return "已发送"
        case .delivered: return "已送达"
        case .failed: return "发送失败"
        }
    }

    private func copyTextToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

// MARK: - Stitch 多柱语音波形视图

private struct VoiceWaveformView: View {
    let color: Color
    let isPlaying: Bool
    let reduceMotion: Bool

    private let heights: [CGFloat] = [7, 13, 18, 10, 16, 12, 19, 9, 14]
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(heights.enumerated()), id: \.offset) { idx, h in
                let animatedH: CGFloat = (isPlaying && !reduceMotion)
                    ? (pulse ? max(6, 22 - h) : h)
                    : h
                Capsule()
                    .fill(color.opacity(isPlaying ? 0.95 : 0.72))
                    .frame(width: 2.5, height: animatedH)
                    .animation(
                        (isPlaying && !reduceMotion)
                            ? .easeInOut(duration: 0.42).repeatForever(autoreverses: true).delay(Double(idx % 3) * 0.1)
                            : .default,
                        value: pulse
                    )
            }
        }
        .frame(height: 20)
        .onAppear {
            pulse = isPlaying
        }
        .onChange(of: isPlaying) { _, playing in
            pulse = playing
        }
    }
}

// MARK: - Stitch 卡片式图片气泡（图 + 暖底信息条）

private struct ImageMessageBubble: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    let record: AttachmentRecord
    let isOutgoing: Bool

    @State private var thumbnail: MediaPreviewThumbnail?
    @State private var isLoading = true

    private var fg: Color { isOutgoing ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme) }
    private var bg: Color { isOutgoing ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme) }

    var body: some View {
        let shape = EasyChatTheme.bubbleShape(isOutgoing: isOutgoing)
        Group {
            if let thumbnail {
                let size = fittedMediaSize(
                    pixelWidth: thumbnail.pixelWidth,
                    pixelHeight: thumbnail.pixelHeight,
                    maxWidth: 256,
                    maxHeight: 230,
                    minWidth: 168,
                    minHeight: 112
                )
                VStack(spacing: 0) {
                    Image(decorative: thumbnail.cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()

                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        Text("原图")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        Spacer(minLength: 4)
                        Text(formatByteSize(record.sizeBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(width: size.width)
                    .background(EasyChatTheme.surfaceLow(scheme))
                }
                .clipShape(shape)
                .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else if isLoading {
                ZStack {
                    shape
                        .fill(EasyChatTheme.surface(scheme))
                        .frame(width: 200, height: 145)
                    ProgressView()
                }
                .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "photo.fill")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.fileName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("图片 · \(formatByteSize(record.sizeBytes))")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(fg)
                .padding(12)
                .background(bg, in: shape)
            }
        }
        .task(id: record.localRelativePath) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        if let cached = await MediaThumbnailCache.shared.cachedThumbnail(for: record.localRelativePath) {
            thumbnail = cached
            isLoading = false
            return
        }
        guard let bytes = await store.loadAttachmentBytes(for: record) else {
            isLoading = false
            return
        }
        thumbnail = await MediaThumbnailCache.shared.thumbnail(for: record, data: bytes)
        isLoading = false
    }
}

// MARK: - Stitch 卡片式视频气泡（封面 + 播放键 + 暖底信息条）

private struct VideoMessageBubble: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    let record: AttachmentRecord
    let isOutgoing: Bool

    @State private var thumbnail: MediaPreviewThumbnail?
    @State private var isLoading = true

    private var fg: Color { isOutgoing ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme) }
    private var bg: Color { isOutgoing ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme) }

    var body: some View {
        let shape = EasyChatTheme.bubbleShape(isOutgoing: isOutgoing)
        Group {
            if let thumbnail {
                let ratio = CGFloat(max(1, thumbnail.pixelHeight)) / CGFloat(max(1, thumbnail.pixelWidth))
                let height = min(200, max(136, (256 * ratio).rounded()))
                VStack(spacing: 0) {
                    ZStack {
                        Image(decorative: thumbnail.cgImage, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 256, height: height)
                            .clipped()

                        Circle()
                            .fill(Color.black.opacity(0.58))
                            .frame(width: 44, height: 44)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            )

                        if let secs = thumbnail.durationSeconds ?? record.durationSeconds {
                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    Text(formatMediaDuration(secs))
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.black.opacity(0.65), in: Capsule())
                                        .padding(8)
                                }
                            }
                        }
                    }
                    .frame(width: 256, height: height)

                    HStack(spacing: 6) {
                        Image(systemName: "video.fill")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        Text(record.fileName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(formatByteSize(record.sizeBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .fixedSize()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(width: 256)
                    .background(EasyChatTheme.surfaceLow(scheme))
                }
                .clipShape(shape)
                .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else if isLoading {
                ZStack {
                    shape
                        .fill(EasyChatTheme.surface(scheme))
                        .frame(width: 256, height: 150)
                    ProgressView()
                }
                .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isOutgoing ? fg.opacity(0.18) : EasyChatTheme.brandTerracotta(scheme).opacity(0.14))
                            .frame(width: 42, height: 42)
                        Image(systemName: "play.fill")
                            .font(.headline)
                            .offset(x: 1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.fileName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(fileExtensionBadge(record.fileName)) 视频 · \(formatByteSize(record.sizeBytes))")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(fg)
                .padding(12)
                .background(bg, in: shape)
            }
        }
        .task(id: record.localRelativePath) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        if let cached = await MediaThumbnailCache.shared.cachedThumbnail(for: record.localRelativePath) {
            thumbnail = cached
            isLoading = false
            return
        }
        guard let bytes = await store.loadAttachmentBytes(for: record) else {
            isLoading = false
            return
        }
        thumbnail = await MediaThumbnailCache.shared.thumbnail(for: record, data: bytes)
        isLoading = false
    }
}

// MARK: - 文档气泡

private struct DocumentMessageBubble: View {
    @Environment(\.colorScheme) private var scheme
    let record: AttachmentRecord
    let isOutgoing: Bool

    private var fg: Color { isOutgoing ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme) }
    private var bg: Color { isOutgoing ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme) }

    var body: some View {
        let meta = fileTypeMetadata(for: record.fileName)
        let shape = EasyChatTheme.bubbleShape(isOutgoing: isOutgoing)
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: meta.icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(meta.badge)
                    .font(.system(size: 8.5, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(isOutgoing ? fg : meta.accentColor)
            .frame(width: 44, height: 44)
            .background(
                isOutgoing ? fg.opacity(0.16) : meta.accentColor.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 10)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(record.fileName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                Text("\(formatByteSize(record.sizeBytes)) · \(meta.label)")
                    .font(.caption2.monospacedDigit())
                    .opacity(0.85)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(fg)
        .frame(minWidth: 210, maxWidth: 272, alignment: .leading)
        .padding(12)
        .background(bg, in: shape)
        .overlay(
            shape.stroke(isOutgoing ? Color.clear : EasyChatTheme.outline(scheme), lineWidth: 1)
        )
    }
}

private func fittedMediaSize(
    pixelWidth: Int,
    pixelHeight: Int,
    maxWidth: CGFloat,
    maxHeight: CGFloat,
    minWidth: CGFloat,
    minHeight: CGFloat
) -> CGSize {
    let w = max(1, CGFloat(pixelWidth))
    let h = max(1, CGFloat(pixelHeight))
    let scale = min(maxWidth / w, maxHeight / h)
    let fittedW = min(maxWidth, max(minWidth, (w * scale).rounded()))
    let fittedH = min(maxHeight, max(minHeight, (h * scale).rounded()))
    return CGSize(width: fittedW, height: fittedH)
}

private func formatMediaDuration(_ seconds: Double) -> String {
    let total = max(1, Int(seconds.rounded()))
    let mins = total / 60
    let secs = total % 60
    return "\(mins):\(String(format: "%02d", secs))"
}

private struct FileTypeMeta {
    let badge: String
    let label: String
    let icon: String
    let accentColor: Color
}

private func fileTypeMetadata(for fileName: String) -> FileTypeMeta {
    let ext = (fileName as NSString).pathExtension.uppercased()
    switch ext {
    case "PDF":
        return FileTypeMeta(badge: "PDF", label: "PDF 文档", icon: "doc.richtext.fill", accentColor: Color(hex: 0xC2410C))
    case "DOC", "DOCX":
        return FileTypeMeta(badge: "DOC", label: "Word 文档", icon: "doc.text.fill", accentColor: Color(hex: 0x2563EB))
    case "XLS", "XLSX", "CSV":
        return FileTypeMeta(badge: ext == "CSV" ? "CSV" : "XLS", label: "表格文档", icon: "tablecells.fill", accentColor: Color(hex: 0x15803D))
    case "PPT", "PPTX":
        return FileTypeMeta(badge: "PPT", label: "演示文稿", icon: "play.rectangle.fill", accentColor: Color(hex: 0xD97706))
    case "MD", "MARKDOWN":
        return FileTypeMeta(badge: "MD", label: "Markdown", icon: "doc.plaintext.fill", accentColor: Color(hex: 0x4D7C0F))
    case "TXT", "LOG", "JSON", "XML", "YAML", "YML":
        return FileTypeMeta(badge: ext, label: "文本文件", icon: "doc.text.fill", accentColor: Color(hex: 0x57534E))
    case "ZIP", "RAR", "7Z", "TAR", "GZ":
        return FileTypeMeta(badge: ext, label: "压缩包", icon: "doc.zipper", accentColor: Color(hex: 0x7C3AED))
    default:
        let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))
        let label = ext.isEmpty ? "文件" : "\(ext) 文件"
        return FileTypeMeta(badge: badge, label: label, icon: "doc.fill", accentColor: Color(hex: 0x0F6E6E))
    }
}

#if os(iOS)
private struct PickedMovieFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            try Self.copy(from: received.file)
        }
    }

    static func copy(from source: URL) throws -> Self {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        _ = try validateMediaQuota(kind: .video, sizeBytes: Int64(size))
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-pick-\(UUID().uuidString).\(ext)")
        try FileManager.default.copyItem(at: source, to: dest)
        return Self(url: dest)
    }
}
#endif
