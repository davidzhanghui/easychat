import EasyChatDomain
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import PhotosUI
#endif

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
    @FocusState private var isInputFocused: Bool
    #if os(iOS)
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var showVideoPicker = false
    #endif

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
                    .frame(maxWidth: .infinity, alignment: .top)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isInputFocused = false
                        dismissKeyboard()
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: store.activeMessages.count) { _, _ in
                    if let lastID = store.activeMessages.last?.msgID {
                        withAnimation {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            // 底部胶囊输入栏（附件快捷入口折叠到左侧 + 菜单）
            HStack(spacing: 8) {
                Menu {
                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        #if os(iOS)
                        showPhotoPicker = true
                        #else
                        importKind = .image
                        showFileImporter = true
                        #endif
                    } label: {
                        Label("图片", systemImage: "photo")
                    }

                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        #if os(iOS)
                        showVideoPicker = true
                        #else
                        importKind = .video
                        showFileImporter = true
                        #endif
                    } label: {
                        Label("视频（≤200MB）", systemImage: "video")
                    }

                    Button {
                        isInputFocused = false
                        dismissKeyboard()
                        importKind = .document
                        showFileImporter = true
                    } label: {
                        Label("文件（PDF/Office/MD）", systemImage: "doc.text")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .frame(width: 34, height: 34)
                        .background(EasyChatTheme.surface(scheme), in: Circle())
                }
                .menuIndicator(.hidden)
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .fixedSize()
                #endif

                Button {
                    isInputFocused = false
                    dismissKeyboard()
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
                .focused($isInputFocused)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(EasyChatTheme.card(scheme), in: Capsule())
                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                .onSubmit {
                    if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        isInputFocused = false
                        dismissKeyboard()
                    } else {
                        sendDraft()
                    }
                }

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
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(EasyChatTheme.surfaceLow(scheme))
        }
        .background(EasyChatTheme.background(scheme))
        .keyboardDismissToolbar()
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: allowedTypes(for: importKind),
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await handlePickedFile(url: url, kind: importKind) }
        }
        #if os(iOS)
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
                ImageMessageBubble(store: store, record: record, isOutgoing: isOut)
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

        case .video(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                VideoMessageBubble(store: store, record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)

        case .document(let record):
            Button {
                store.activeSheet = .previewFile(message)
            } label: {
                DocumentMessageBubble(record: record, isOutgoing: isOut)
            }
            .buttonStyle(.plain)
        }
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
            data: data,
            fileName: url.lastPathComponent,
            mimeType: mimeType,
            kind: resolvedKind
        )
    }

    #if os(iOS)
    private func handlePickedPhotoItem(_ item: PhotosPickerItem) async {
        defer { selectedPhotoItem = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                store.errorBanner = "读取相册图片失败"
                return
            }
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
            defer { try? FileManager.default.removeItem(at: movie.url) }

            let attrs = try? FileManager.default.attributesOfItem(atPath: movie.url.path)
            if let fileSize = attrs?[.size] as? NSNumber,
               fileSize.int64Value > MediaKind.video.maxAllowedBytes {
                store.errorBanner = "视频超出上限（最大 \(formatByteSize(MediaKind.video.maxAllowedBytes))）"
                return
            }

            let data = try Data(contentsOf: movie.url)
            let ext = movie.url.pathExtension.isEmpty ? "mov" : movie.url.pathExtension.lowercased()
            let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/quicktime"
            let fileName = "VID-\(Int(Date().timeIntervalSince1970)).\(ext)"
            await store.sendAttachment(
                data: data,
                fileName: fileName,
                mimeType: mimeType,
                kind: .video
            )
        } catch {
            store.errorBanner = "读取相册视频失败：\(error.localizedDescription)"
        }
    }
    #endif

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
        Group {
            if let thumbnail {
                let size = fittedMediaSize(
                    pixelWidth: thumbnail.pixelWidth,
                    pixelHeight: thumbnail.pixelHeight,
                    maxWidth: 230,
                    maxHeight: 240,
                    minWidth: 120,
                    minHeight: 96
                )
                ZStack(alignment: .bottomTrailing) {
                    Image(decorative: thumbnail.cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                    Text(formatByteSize(record.sizeBytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(7)
                }
                .clipShape(RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
            } else if isLoading {
                ZStack {
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .fill(EasyChatTheme.surface(scheme))
                        .frame(width: 180, height: 135)
                    ProgressView()
                }
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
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
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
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
        Group {
            if let thumbnail {
                let ratio = CGFloat(max(1, thumbnail.pixelHeight)) / CGFloat(max(1, thumbnail.pixelWidth))
                let height = min(220, max(140, (230 * ratio).rounded()))
                ZStack {
                    Image(decorative: thumbnail.cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 230, height: height)
                        .clipped()

                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.72)],
                        startPoint: .center,
                        endPoint: .bottom
                    )

                    Circle()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: 44, height: 44)
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        )

                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Text(record.fileName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if let secs = thumbnail.durationSeconds ?? record.durationSeconds {
                                Text(formatMediaDuration(secs))
                                    .font(.caption2.monospacedDigit())
                            }
                            Text(formatByteSize(record.sizeBytes))
                                .font(.caption2.monospacedDigit())
                                .opacity(0.9)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                }
                .frame(width: 230, height: height)
                .clipShape(RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
            } else if isLoading {
                ZStack {
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .fill(EasyChatTheme.surface(scheme))
                        .frame(width: 230, height: 148)
                    ProgressView()
                }
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
            } else {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isOutgoing ? Color.white.opacity(0.18) : EasyChatTheme.primaryContainer(scheme).opacity(0.12))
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
                .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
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

private struct DocumentMessageBubble: View {
    @Environment(\.colorScheme) private var scheme
    let record: AttachmentRecord
    let isOutgoing: Bool

    private var fg: Color { isOutgoing ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme) }
    private var bg: Color { isOutgoing ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme) }

    var body: some View {
        let meta = fileTypeMetadata(for: record.fileName)
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: meta.icon)
                    .font(.system(size: 17, weight: .semibold))
                Text(meta.badge)
                    .font(.system(size: 8.5, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(isOutgoing ? .white : meta.accentColor)
            .frame(width: 44, height: 44)
            .background(
                isOutgoing ? Color.white.opacity(0.2) : meta.accentColor.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 10)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(record.fileName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                Text("\(meta.label) · \(formatByteSize(record.sizeBytes))")
                    .font(.caption2.monospacedDigit())
                    .opacity(0.85)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(fg)
        .frame(minWidth: 190, maxWidth: 256, alignment: .leading)
        .padding(12)
        .background(bg, in: RoundedRectangle(cornerRadius: EasyChatTheme.bubbleRadius))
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
        return FileTypeMeta(badge: "MD", label: "Markdown 文档", icon: "doc.plaintext.fill", accentColor: Color(hex: 0x4D7C0F))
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
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("easychat-pick-\(UUID().uuidString).\(ext)")
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}
#endif
