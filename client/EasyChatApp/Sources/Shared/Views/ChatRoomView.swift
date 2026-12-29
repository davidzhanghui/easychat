import EasyChatDomain
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import AVFoundation
import UIKit
#else
import AppKit
#endif

/// Stitch「聊天对话」核心视图（非对称气泡、多柱语音波形、媒体卡片底栏、多行输入、失败重试、录音独立控制条）。
public struct ChatRoomView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let contact: ContactRecord
    var showBackButton: Bool = false
    var isDesktop: Bool = false
    var onBack: (() -> Void)? = nil
    var onShowInfo: (() -> Void)? = nil

    #if os(macOS)
    @State private var draftText: String = ""
    #endif
    @State private var showFileImporter = false
    @State private var importKind: MediaKind = .document
    @State private var pendingDeleteMessage: ChatMessage?
    #if os(iOS)
    @State private var mode: ComposerMode = .idle
    @State private var showCamera = false
    @State private var mediaPickerScope: MediaPickerScope?
    @State private var stagedFiles: [StagedImportFile] = []
    @State private var showPendingFilesSheet = false
    #endif

    public init(
        store: AppStore,
        contact: ContactRecord,
        showBackButton: Bool = false,
        isDesktop: Bool = false,
        onBack: (() -> Void)? = nil,
        onShowInfo: (() -> Void)? = nil
    ) {
        self.store = store
        self.contact = contact
        self.showBackButton = showBackButton
        self.isDesktop = isDesktop
        self.onBack = onBack
        self.onShowInfo = onShowInfo
    }

    public var body: some View {
        VStack(spacing: 0) {
            roomHeader

            Divider().overlay(EasyChatTheme.outline(scheme))

            messageStream

            #if os(iOS)
            Divider().overlay(EasyChatTheme.outline(scheme))

            MobileComposer(mode: $mode, store: store, conversationID: contact.mailboxID,
                           pick: pickAttachment, sendVoice: stopAndSendVoiceRecording)
            #else
            MacComposerView(
                store: store,
                draftText: $draftText,
                onSendText: sendDraft,
                onPickMedia: { kind in
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    importKind = kind
                    showFileImporter = true
                },
                onStartRecording: startVoiceRecording,
                onStopAndSendRecording: stopAndSendVoiceRecording
            )
            #endif
        }
        #if os(macOS)
        .onChange(of: contact.mailboxID) { _, _ in
            if !store.voiceRecorder.isRecording {
                draftText = ""
            }
        }
        #endif
        .background(EasyChatTheme.background(scheme))
        #if os(iOS)
        .ignoresSafeArea(.keyboard, edges: mode == .attachments || mode == .emoji ? .bottom : [])
        #endif
        #if os(iOS)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedTypes(for: importKind),
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task { await stagePickedFiles(urls: urls, kind: importKind) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            ChatCamera(captured: handleCapture)
                .ignoresSafeArea()
        }
        .fullScreenCover(item: $mediaPickerScope) { scope in
            WeChatMediaPicker(initialScope: scope) { items in
                Task { await sendPreparedMediaItems(items) }
            }
        }
        .sheet(isPresented: $showPendingFilesSheet, onDismiss: {
            if !stagedFiles.isEmpty {
                stagedFiles.forEach { $0.cleanup() }
                stagedFiles = []
            }
        }) {
            PendingFilesConfirmSheet(
                files: $stagedFiles,
                onCancel: {
                    showPendingFilesSheet = false
                },
                onSend: { items in
                    showPendingFilesSheet = false
                    Task { await sendPreparedMediaItems(items) }
                }
            )
        }
        #else
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedTypes(for: importKind),
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await handlePickedFile(url: url, kind: importKind) }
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
                CircleIconButton(systemImage: "chevron.left", label: "返回") {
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

            if let onShowInfo {
                CircleIconButton(systemImage: "ellipsis", label: "聊天信息") {
                    onShowInfo()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(EasyChatTheme.surfaceLow(scheme))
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
                                Text(verbatim: EasyChatTimeFormat.roomHeaderDate(message.createdAt, locale: locale))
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
                #if os(macOS)
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
                }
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
                                store.statusBanner = L("已复制文本内容", locale: locale)
                            } label: {
                                Label("复制文本", systemImage: "doc.on.doc")
                            }
                        }
                        #if os(macOS)
                        if let attachment = message.content.attachment {
                            Button {
                                Task { await saveAttachmentOnMacOS(attachment) }
                            } label: {
                                Label("另存为", systemImage: "square.and.arrow.down")
                            }
                        }
                        #endif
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
                            Text(verbatim: "· \(deliveryLabel(message.state))")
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
            Text(verbatim: text)
                .font(.body)
                .lineSpacing(3)
                .foregroundStyle(fg)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bg, in: shape)

        case .image(let record):
            ImageMessageBubble(store: store, record: record, isOutgoing: isOut) {
                store.activeSheet = .previewImage(message)
            }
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
            VideoMessageBubble(store: store, record: record, isOutgoing: isOut) {
                store.activeSheet = .previewFile(message)
            }
            .accessibilityLabel("视频 \(record.fileName)，\(formatByteSize(record.sizeBytes))，轻点播放")

        case .document(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                DocumentMessageBubble(record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)
            .contentShape(shape)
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
            store.errorBanner = LF("无法启动录音：%@", locale: locale, error.localizedDescription)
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
        case .photo: mediaPickerScope = .all
        case .video: mediaPickerScope = .videosOnly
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

    private func stagePickedFiles(urls: [URL], kind: MediaKind) async {
        guard store.selectedConversationID == contact.mailboxID else { return }
        let outcome = await StagedImportFile.stage(from: urls, preferredKind: kind)
        guard store.selectedConversationID == contact.mailboxID else {
            outcome.staged.forEach { $0.cleanup() }
            return
        }
        if !outcome.failures.isEmpty {
            store.errorBanner = "部分文件无法读取：\(outcome.failures.joined(separator: "、"))"
        }
        guard !outcome.staged.isEmpty else { return }
        stagedFiles.forEach { $0.cleanup() }
        stagedFiles = outcome.staged
        showPendingFilesSheet = true
    }

    private func sendPreparedMediaItems(_ items: [PreparedOutgoingMedia]) async {
        defer {
            items.forEach { $0.cleanup() }
        }
        for item in items {
            guard store.selectedConversationID == contact.mailboxID else { return }
            if let assetID = item.assetLocalIdentifier {
                LocalExportLedger.shared.recordAlbumMedia(
                    sha256: item.contentSHA256,
                    assetLocalIdentifier: assetID,
                    source: .sentFromAlbum
                )
            } else if item.sourceBookmarkData != nil || item.kind == .document || item.kind == .audio {
                LocalExportLedger.shared.recordExportedFile(
                    sha256: item.contentSHA256,
                    fileName: item.fileName,
                    bookmarkData: item.sourceBookmarkData,
                    source: .sentFromFiles
                )
            }
            await store.sendAttachment(
                fileURL: item.fileURL,
                fileName: item.fileName,
                mimeType: item.mimeType,
                kind: item.kind
            )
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
        case .pending, .sending: return L("发送中…", locale: locale)
        case .relayAccepted: return L("已发送", locale: locale)
        case .delivered: return L("已送达", locale: locale)
        case .failed: return L("发送失败", locale: locale)
        }
    }

    #if os(macOS)
    private func saveAttachmentOnMacOS(_ attachment: AttachmentRecord) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.fileName
        panel.canCreateDirectories = true
        panel.prompt = L("保存文件", locale: locale)
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        do {
            try await store.exportAttachment(record: attachment, toFile: dst)
            store.statusBanner = LF("已保存至：%@", locale: locale, dst.lastPathComponent)
        } catch {
            store.errorBanner = LF("保存失败：%@", locale: locale, error.localizedDescription)
        }
    }
    #endif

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
    let onTap: () -> Void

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
                Button(action: onTap) {
                    VStack(spacing: 0) {
                        Image(decorative: thumbnail.cgImage, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .contentShape(Rectangle())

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
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            } else if isLoading {
                Button(action: onTap) {
                    ZStack {
                        shape
                            .fill(EasyChatTheme.surface(scheme))
                            .frame(width: 200, height: 145)
                        ProgressView()
                    }
                    .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            } else {
                Button(action: onTap) {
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
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            }
        }
        // 异步缩略图就绪后重建 Button 命中区域，避免沿用占位高度导致下半区无法点击
        .id(thumbnail != nil)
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
    let onTap: () -> Void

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
                Button(action: onTap) {
                    VStack(spacing: 0) {
                        ZStack {
                            Image(decorative: thumbnail.cgImage, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 256, height: height)
                                .clipped()
                                .contentShape(Rectangle())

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
                        .clipped()
                        .contentShape(Rectangle())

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
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            } else if isLoading {
                Button(action: onTap) {
                    ZStack {
                        shape
                            .fill(EasyChatTheme.surface(scheme))
                            .frame(width: 256, height: 150)
                        ProgressView()
                    }
                    .overlay(shape.stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            } else {
                Button(action: onTap) {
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
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .contentShape(shape)
            }
        }
        .id(thumbnail != nil)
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
    @Environment(\.locale) private var locale
    let record: AttachmentRecord
    let isOutgoing: Bool

    private var fg: Color { isOutgoing ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme) }
    private var bg: Color { isOutgoing ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme) }

    var body: some View {
        let meta = fileTypeMetadata(for: record.fileName, locale: locale)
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
        .contentShape(shape)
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

private func fileTypeMetadata(for fileName: String, locale: Locale) -> FileTypeMeta {
    let ext = (fileName as NSString).pathExtension.uppercased()
    switch ext {
    case "PDF":
        return FileTypeMeta(badge: "PDF", label: L("PDF 文档", locale: locale), icon: "doc.richtext.fill", accentColor: Color(hex: 0xC2410C))
    case "DOC", "DOCX":
        return FileTypeMeta(badge: "DOC", label: L("Word 文档", locale: locale), icon: "doc.text.fill", accentColor: Color(hex: 0x2563EB))
    case "XLS", "XLSX", "CSV":
        return FileTypeMeta(badge: ext == "CSV" ? "CSV" : "XLS", label: L("表格文档", locale: locale), icon: "tablecells.fill", accentColor: Color(hex: 0x15803D))
    case "PPT", "PPTX":
        return FileTypeMeta(badge: "PPT", label: L("演示文稿", locale: locale), icon: "play.rectangle.fill", accentColor: Color(hex: 0xD97706))
    case "MD", "MARKDOWN":
        return FileTypeMeta(badge: "MD", label: "Markdown", icon: "doc.plaintext.fill", accentColor: Color(hex: 0x4D7C0F))
    case "TXT", "LOG", "JSON", "XML", "YAML", "YML":
        return FileTypeMeta(badge: ext, label: L("文本文件", locale: locale), icon: "doc.text.fill", accentColor: Color(hex: 0x57534E))
    case "ZIP", "RAR", "7Z", "TAR", "GZ":
        return FileTypeMeta(badge: ext, label: L("压缩包", locale: locale), icon: "doc.zipper", accentColor: Color(hex: 0x7C3AED))
    default:
        let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))
        let label = ext.isEmpty ? L("文件", locale: locale) : LF("%@ 文件", locale: locale, ext)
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
