import AVFoundation
import AVKit
import EasyChatDomain
import PDFKit
import QuickLook
import SwiftUI
import WebKit

#if os(iOS)
import UIKit
#else
import AppKit
import QuickLookUI
#endif

/// Stitch「视频与文档预览」全类型预览视图：
/// - PDF：`PDFKit` 内存直接渲染（支持多页滚动、缩放与文字选择，零明文临时文件）；
/// - Markdown / HTML：`WKWebView`（非持久化存储、拦截外链）直接渲染，并用原生 TextKit 视图支持「源码」模式；
/// - 图片：内存高清原图缩放预览（兼容历史按 `.document` 发送的截图）；
/// - 视频：原生 `AVKit` 播放器（iOS 显式启用 `.playback` / `.moviePlayback` 会话确保静音开关下仍正常发声）；
/// - Office（PPT/Word/Excel/iWork）及其他文件：原生内嵌 QuickLook（macOS `QLPreviewView` / iOS `QLPreviewController`），关闭后自动销毁临时解密副本。
public struct FilePreviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    let message: ChatMessage

    private enum PreviewContentKind {
        case video
        case image
        case pdf
        case markdown
        case html
        case office
        case plainText
        case binary
    }

    private enum RichPreviewMode: String, CaseIterable, Identifiable {
        case rendered = "渲染"
        case source = "源码"
        var id: String { rawValue }
    }

    @State private var contentKind: PreviewContentKind = .binary
    @State private var previewMode: RichPreviewMode = .rendered
    @State private var rawData: Data?
    @State private var sourceText: String?
    @State private var tempDirURL: URL?
    @State private var tempFileURL: URL?
    @State private var player: AVPlayer?
    @State private var imageScale: CGFloat = 1.0
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var showConfirmDelete = false
    @State private var exportFeedback: String?
    #if os(iOS)
    @State private var shareFileURL: URL?
    @State private var saving = false
    #endif

    public init(store: AppStore, message: ChatMessage) {
        self.store = store
        self.message = message
    }

    public var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            if let att = message.content.attachment {
                macTopBar(for: att)
                Divider().overlay(EasyChatTheme.outline(scheme))
                previewBody(for: att)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        StatusToastOverlay(message: $exportFeedback)
                    }
            }
        }
        .background(EasyChatTheme.background(scheme))
        .frame(minWidth: 680, minHeight: 560)
        .alert("从本机永久删除该文件？", isPresented: $showConfirmDelete) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let id = message.msgID
                Task {
                    await store.deleteLocalMessage(msgID: id)
                    dismiss()
                }
            }
        } message: {
            Text("服务端无文件副本，从本机加密库永久删除后无法恢复。")
        }
        .task {
            await loadPreview()
        }
        .onDisappear {
            player?.pause()
            player = nil
            cleanupTempFile()
        }
        #else
        NavigationStack {
            VStack(spacing: 12) {
                if let att = message.content.attachment {
                    headerCard(for: att)

                    if contentKind == .markdown || contentKind == .html {
                        Picker("视图模式", selection: $previewMode) {
                            ForEach(RichPreviewMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                        .padding(.horizontal)
                    }

                    previewBody(for: att)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    bottomActionBar(for: att)
                }
            }
            .padding(.top, 12)
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("本地文件预览")
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .top) {
                StatusToastOverlay(message: $exportFeedback).fixedSize(horizontal: false, vertical: true)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .alert("从本机永久删除该文件？", isPresented: $showConfirmDelete) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let id = message.msgID
                Task {
                    await store.deleteLocalMessage(msgID: id)
                    dismiss()
                }
            }
        } message: {
            Text("服务端无文件副本，从本机加密库永久删除后无法恢复。")
        }
        .task {
            await loadPreview()
        }
        .onDisappear {
            if contentKind == .video {
                player?.pause()
                player = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } else {
                player = nil
            }
            cleanupTempFile()
            if let shareFileURL {
                try? FileManager.default.removeItem(at: shareFileURL)
                self.shareFileURL = nil
            }
        }
        #endif
    }

    #if os(macOS)
    private func macTopBar(for att: AttachmentRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: iconName(for: contentKind, att: att))
                .font(.title3)
                .foregroundStyle(EasyChatTheme.primary(scheme))

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: att.fileName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(fileExtensionBadge(att.fileName)) · \(formatByteSize(att.sizeBytes)) · 已加密存于本机")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if contentKind == .markdown || contentKind == .html {
                    Picker("视图模式", selection: $previewMode) {
                        ForEach(RichPreviewMode.allCases) { mode in
                            Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 160)
                } else if contentKind == .image {
                    macImageZoomPill
                }

                Button {
                    saveFileOnMacOS(att: att)
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isLoading ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                        .frame(width: 32, height: 32)
                        .background(
                            isLoading ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .accessibilityLabel("另存为")
                .help("另存为")

                Button {
                    showConfirmDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
                        .frame(width: 32, height: 32)
                        .background(EasyChatTheme.dangerContainer(scheme), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("从本机永久删除该文件")
                .help("从本机永久删除该文件")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(EasyChatTheme.surfaceLow(scheme))
    }

    private var macImageZoomPill: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { imageScale = max(1.0, imageScale - 0.5) }
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(imageScale <= 1.01)
            .accessibilityLabel("缩小图片")

            Button {
                withAnimation(.easeOut(duration: 0.18)) { imageScale = 1.0 }
            } label: {
                Text("\(Int((imageScale * 100).rounded()))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 38)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("重置缩放比例")

            Button {
                withAnimation(.easeOut(duration: 0.16)) { imageScale = min(4.0, imageScale + 0.5) }
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(imageScale >= 3.99)
            .accessibilityLabel("放大图片")
        }
        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(EasyChatTheme.surface(scheme), in: Capsule())
    }
    #endif

    private func headerCard(for att: AttachmentRecord) -> some View {
        HStack {
            Image(systemName: iconName(for: contentKind, att: att))
                .font(.title2)
                .foregroundStyle(EasyChatTheme.primary(scheme))
            VStack(alignment: .leading, spacing: 2) {
                Text(att.fileName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Text("\(fileExtensionBadge(att.fileName)) · \(formatByteSize(att.sizeBytes)) · 已加密存于本机")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }
            Spacer()
            LocalStatusPill("云端 0 KB")
        }
        .padding()
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
        .padding(.horizontal)
    }

    private func bottomActionBar(for att: AttachmentRecord) -> some View {
        VStack(spacing: 8) {
            Divider().overlay(EasyChatTheme.outline(scheme))
            #if os(macOS)
            if let exportFeedback {
                Text(exportFeedback)
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.sage(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            #endif
            HStack(spacing: 10) {
                #if os(macOS)
                Button {
                    saveFileOnMacOS(att: att)
                } label: {
                    Label("另存为", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(rawData == nil ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                        .background(
                            rawData == nil ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(rawData == nil)
                #else
                if contentKind == .video, let url = tempFileURL {
                    AlbumActions(
                        payload: .video(fileURL: url, fileName: att.fileName, mimeType: att.mimeType),
                        shareURL: url,
                        saving: $saving,
                        feedback: $exportFeedback
                    )
                } else if contentKind == .image, let rawData {
                    AlbumActions(
                        payload: .photo(data: rawData, fileName: att.fileName),
                        shareURL: tempFileURL ?? shareFileURL,
                        saving: $saving,
                        feedback: $exportFeedback
                    )
                } else if let url = tempFileURL ?? shareFileURL {
                    FileExportActions(fileURL: url, fileName: att.fileName, feedback: $exportFeedback)
                } else {
                    Label("存储到文件", systemImage: "folder.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .background(EasyChatTheme.surfaceHigh(scheme), in: Capsule())
                }
                #endif

                Button {
                    showConfirmDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
                        .frame(width: 44, height: 44)
                        .background(EasyChatTheme.dangerContainer(scheme), in: Circle())
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .disabled(saving)
                #endif
                .accessibilityLabel("从本机永久删除该文件")
                .help("从本机永久删除该文件")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(EasyChatTheme.surfaceLow(scheme))
    }

    #if os(macOS)
    private func saveFileOnMacOS(att: AttachmentRecord) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = att.fileName
        panel.canCreateDirectories = true
        panel.prompt = L("保存文件", locale: locale)
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        if let data = rawData {
            do {
                try data.write(to: dst, options: .atomic)
                exportFeedback = LF("已保存至：%@", locale: locale, dst.lastPathComponent)
            } catch {
                exportFeedback = LF("保存失败：%@", locale: locale, error.localizedDescription)
            }
        } else {
            Task {
                do {
                    try await store.exportAttachment(record: att, toFile: dst)
                    exportFeedback = LF("已保存至：%@", locale: locale, dst.lastPathComponent)
                } catch {
                    exportFeedback = LF("保存失败：%@", locale: locale, error.localizedDescription)
                }
            }
        }
    }
    #endif

    @ViewBuilder
    private func previewBody(for att: AttachmentRecord) -> some View {
        if let loadError {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(EasyChatTheme.danger(scheme))
                Text(loadError)
                    .font(.subheadline)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在从本机加密库解密文件…")
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch contentKind {
            case .video:
                if let player {
                    PlatformVideoPlayerView(player: player)
                        .frame(minHeight: 280)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal)
                }

            case .image:
                if let data = rawData, let image = makePlatformImage(from: data) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(EasyChatTheme.surfaceLow(scheme))
                        image
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(imageScale)
                            .padding(8)
                            .gesture(
                                MagnificationGesture()
                                    .onChanged { val in imageScale = max(1, min(val, 4)) }
                                    .onEnded { _ in if imageScale < 1.05 { imageScale = 1 } }
                            )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                    )
                    .padding(.horizontal)
                } else {
                    errorPlaceholder("无法解码该图片文件")
                }

            case .pdf:
                if let data = rawData, let document = PDFDocument(data: data) {
                    PlatformPDFView(document: document)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                        )
                        .padding(.horizontal)
                } else {
                    errorPlaceholder("无法解析该 PDF 文档")
                }

            case .markdown:
                if previewMode == .rendered, let sourceText {
                    let html = MarkdownHTMLRenderer.renderDocument(
                        markdown: sourceText,
                        isDark: scheme == .dark
                    )
                    PlatformWebView(
                        html: html,
                        allowsJavaScript: false,
                        isDark: scheme == .dark
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                    )
                    .padding(.horizontal)
                } else if let sourceText {
                    sourceTextView(sourceText)
                }

            case .html:
                if previewMode == .rendered, let sourceText {
                    PlatformWebView(
                        html: sourceText,
                        allowsJavaScript: true,
                        isDark: scheme == .dark
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                    )
                    .padding(.horizontal)
                } else if let sourceText {
                    sourceTextView(sourceText)
                }

            case .plainText:
                if let sourceText {
                    sourceTextView(sourceText)
                }

            case .office, .binary:
                if let tempFileURL {
                    PlatformQuickLookView(url: tempFileURL)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                        )
                        .padding(.horizontal)
                } else {
                    errorPlaceholder("无法准备临时预览副本")
                }
            }
        }
    }

    private func sourceTextView(_ text: String) -> some View {
        let ext = ((message.content.attachment?.fileName ?? "") as NSString).pathExtension
        let language = contentKind == .markdown ? "md" : contentKind == .html ? "html" : ext
        return HighlightedSourceView(text: text, language: language, isDark: scheme == .dark)
            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 14))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
            )
            .padding(.horizontal)
    }

    private func errorPlaceholder(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.badge.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(EasyChatTheme.danger(scheme))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadPreview() async {
        defer { isLoading = false }
        guard let att = message.content.attachment else {
            loadError = "未找到附件信息"
            return
        }
        guard let data = await store.loadAttachmentBytes(for: att) else {
            loadError = "无法从本机加密库读取并解密该文件"
            return
        }

        guard !Task.isCancelled else { return }
        let detected = Self.detectKind(for: att, data: data)
        self.contentKind = detected
        #if os(macOS)
        self.rawData = data
        #else
        if detected != .video {
            self.rawData = data
        }
        #endif

        switch detected {
        case .video:
            guard let url = writeTempFile(data: data, fileName: att.fileName, blobID: att.blobID) else {
                return
            }
            #if os(iOS)
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true)
            } catch {
                // 会话激活失败不阻塞画面播放
            }
            #endif
            let avPlayer = AVPlayer(url: url)
            avPlayer.isMuted = false
            avPlayer.volume = 1.0
            self.player = avPlayer

        case .image, .pdf:
            // PDF 与图片均直接从内存渲染，零明文临时文件；iOS 仅按需准备分享副本并在关闭时删除
            #if os(iOS)
            prepareShareCopyOnIOS(data: data, fileName: att.fileName)
            #endif

        case .markdown, .html:
            self.previewMode = .rendered
            self.sourceText = Self.decodeText(from: data, allowLegacyEncodings: true) ?? ""
            #if os(iOS)
            prepareShareCopyOnIOS(data: data, fileName: att.fileName)
            #endif

        case .plainText:
            let allowLegacy = Self.isExplicitTextExtension((att.fileName as NSString).pathExtension.lowercased())
            self.sourceText = Self.decodeText(from: data, allowLegacyEncodings: allowLegacy) ?? ""
            #if os(iOS)
            prepareShareCopyOnIOS(data: data, fileName: att.fileName)
            #endif

        case .office, .binary:
            _ = writeTempFile(data: data, fileName: att.fileName, blobID: att.blobID)
        }
    }

    #if os(iOS)
    private func prepareShareCopyOnIOS(data: Data, fileName: String) {
        let safeName = (fileName as NSString).lastPathComponent
        let finalName = safeName.isEmpty ? "EasyChat-File" : safeName
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-share-\(UUID().uuidString)-\(finalName)")
        if (try? data.write(to: url, options: .atomic)) != nil {
            self.shareFileURL = url
        }
    }
    #endif

    private func writeTempFile(data: Data, fileName: String, blobID: String) -> URL? {
        cleanupTempFile()
        let safeName = (fileName as NSString).lastPathComponent
        let finalName = safeName.isEmpty ? blobID : safeName
        let dirURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-preview-\(UUID().uuidString)", isDirectory: true)
        let tempURL = dirURL.appendingPathComponent(finalName)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try data.write(to: tempURL, options: .atomic)
            self.tempDirURL = dirURL
            self.tempFileURL = tempURL
            return tempURL
        } catch {
            try? FileManager.default.removeItem(at: dirURL)
            loadError = "写入临时预览副本失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func cleanupTempFile() {
        if let tempDirURL {
            try? FileManager.default.removeItem(at: tempDirURL)
            self.tempDirURL = nil
            self.tempFileURL = nil
        } else if let tempFileURL {
            try? FileManager.default.removeItem(at: tempFileURL)
            self.tempFileURL = nil
        }
    }

    private static let officeExtensions: Set<String> = [
        "ppt", "pptx", "pps", "ppsx", "pot", "potx", "key", "odp",
        "doc", "docx", "dot", "dotx", "pages", "rtf", "odt",
        "xls", "xlsx", "xlt", "xltx", "numbers", "ods",
    ]

    private static func isExplicitTextExtension(_ ext: String) -> Bool {
        ["txt", "csv", "log"].contains(ext) || SourceSyntax.supports(ext)
    }

    private static func isOfficeMIME(_ mime: String) -> Bool {
        mime == "application/vnd.ms-powerpoint"
            || mime == "application/msword"
            || mime == "application/vnd.ms-excel"
            || mime == "application/rtf"
            || mime == "text/rtf"
            || mime.hasPrefix("application/vnd.openxmlformats-officedocument.")
    }

    private static func detectKind(for att: AttachmentRecord, data: Data) -> PreviewContentKind {
        let ext = (att.fileName as NSString).pathExtension.lowercased()
        let mime = att.mimeType.lowercased()

        if att.kind == .video || ["mp4", "mov", "m4v"].contains(ext) || mime.hasPrefix("video/") {
            return .video
        }
        if att.kind == .image
            || ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff"].contains(ext)
            || mime.hasPrefix("image/") {
            return .image
        }
        if ext == "pdf" || mime == "application/pdf" {
            return .pdf
        }
        if ["md", "markdown", "mdown"].contains(ext) || mime == "text/markdown" {
            return .markdown
        }
        if ext == "html" || ext == "htm" || mime == "text/html" {
            return .html
        }
        if officeExtensions.contains(ext) || isOfficeMIME(mime) {
            return .office
        }
        if data.count <= 2 * 1024 * 1024 {
            if isExplicitTextExtension(ext),
               decodeText(from: data, allowLegacyEncodings: true) != nil {
                return .plainText
            }
            if !data.contains(0x00), decodeText(from: data, allowLegacyEncodings: false) != nil {
                return .plainText
            }
        }
        return .binary
    }

    private static func decodeText(from data: Data, allowLegacyEncodings: Bool) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        }
        guard allowLegacyEncodings else {
            return nil
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        if let gb = String(data: data, encoding: gbEncoding) {
            return gb
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private func iconName(for kind: PreviewContentKind, att: AttachmentRecord) -> String {
        switch kind {
        case .video:
            return "video.fill"
        case .image:
            return "photo.fill"
        case .pdf:
            return "doc.richtext.fill"
        case .markdown:
            return "doc.plaintext.fill"
        case .html:
            return "globe"
        case .office:
            let ext = (att.fileName as NSString).pathExtension.lowercased()
            if ["ppt", "pptx", "pps", "ppsx", "pot", "potx", "key", "odp"].contains(ext) {
                return "play.rectangle.fill"
            }
            if ["xls", "xlsx", "xlt", "xltx", "numbers", "ods"].contains(ext) {
                return "tablecells.fill"
            }
            return "doc.text.fill"
        case .plainText:
            return "doc.text.fill"
        case .binary:
            return "doc.fill"
        }
    }

    private func makePlatformImage(from data: Data) -> Image? {
        #if os(iOS)
        guard let ui = UIImage(data: data) else { return nil }
        return Image(uiImage: ui)
        #else
        guard let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
        #endif
    }
}

// MARK: - 原生 AVKit 播放器

#if os(macOS)
private struct PlatformVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}
#else
private struct PlatformVideoPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.player = player
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        uiViewController.player = nil
    }
}
#endif

// MARK: - 原生 PDFKit 视图（内存直读，零临时明文文件）

#if os(macOS)
private struct PlatformPDFView: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
        }
    }
}
#else
private struct PlatformPDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document !== document {
            uiView.document = document
        }
    }
}
#endif

// MARK: - 原生 TextKit 源码视图（大 HTML/Markdown 分块视口渲染，避免 SwiftUI 空白）

private struct HighlightedSourceView: View {
    let text: String
    let language: String
    let isDark: Bool
    @State private var tokens: [SourceSyntax.Token] = []

    var body: some View {
        PlatformSourceCodeView(text: text, tokens: tokens, isDark: isDark)
            .task(id: language) {
                let worker = Task.detached(priority: .userInitiated) { [text, language] in
                    SourceSyntax.tokens(in: text, extension: language)
                }
                let result = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                if !Task.isCancelled { tokens = result }
            }
    }
}

#if os(macOS)
private typealias SourceColor = NSColor
private typealias SourceFont = NSFont
#else
private typealias SourceColor = UIColor
private typealias SourceFont = UIFont
#endif

@MainActor
private final class SourceCodeCoordinator {
    private var lastText: String?
    private var lastIsDark: Bool?
    private var lastTokenCount = 0

    func update(_ storage: NSTextStorage, source: PlatformSourceCodeView) {
        let dark = source.isDark
        guard lastText != source.text || lastIsDark != dark || lastTokenCount != source.tokens.count else { return }
        lastIsDark = dark
        lastTokenCount = source.tokens.count
        storage.beginEditing()
        defer { storage.endEditing() }
        if lastText != source.text {
            lastText = source.text
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: source.text)
        }
        let palette: [SourceSyntax.Kind: SourceColor] = [
            .keyword: color(dark ? 0xDBB2FF : 0x7736A0),
            .key: color(dark ? 0x90CAFF : 0x07569B),
            .string: color(dark ? 0xB8DA8B : 0x356313),
            .number: color(dark ? 0xFFB59D : 0x9B2F00),
            .literal: color(dark ? 0xFFAEC6 : 0xAA2753),
            .comment: color(dark ? 0xACAFA7 : 0x666960),
        ]
        storage.setAttributes([
            .font: SourceFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: color(dark ? 0xEEECE6 : 0x1C1C19),
        ], range: NSRange(location: 0, length: storage.length))
        for token in source.tokens {
            if let value = palette[token.kind] {
                storage.addAttribute(.foregroundColor, value: value, range: token.range)
            }
        }
    }

    private func color(_ rgb: Int) -> SourceColor {
        SourceColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

#if os(macOS)
private struct PlatformSourceCodeView: NSViewRepresentable {
    let text: String
    let tokens: [SourceSyntax.Token]
    let isDark: Bool

    func makeCoordinator() -> SourceCodeCoordinator {
        SourceCodeCoordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let storage = (nsView.documentView as? NSTextView)?.textStorage else { return }
        context.coordinator.update(storage, source: self)
    }
}
#else
private struct PlatformSourceCodeView: UIViewRepresentable {
    let text: String
    let tokens: [SourceSyntax.Token]
    let isDark: Bool

    func makeCoordinator() -> SourceCodeCoordinator {
        SourceCodeCoordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textContainerInset = UIEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        view.textContainer.lineBreakMode = .byWordWrapping
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.update(uiView.textStorage, source: self)
    }
}
#endif

// MARK: - 原生内嵌 QuickLook（PPT / Word / Excel / iWork / 其他文件）

#if os(macOS)
private struct PlatformQuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.shouldCloseWithWindow = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        if nsView.previewItem?.previewItemURL != url {
            nsView.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        nsView.previewItem = nil
        nsView.close()
    }
}
#else
private struct PlatformQuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            uiViewController.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}
#endif

// MARK: - 安全 WKWebView（非持久化存储、拦截外链跳转、内容去重避免重绘滚动重置）

@MainActor
private final class SafeWebViewCoordinator: NSObject, WKNavigationDelegate {
    var lastLoadedHTML: String?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "data" {
            decisionHandler(.allow)
        } else {
            // 阻止外部网络请求或跳转离开沙箱，确保零隐私泄漏
            decisionHandler(.cancel)
        }
    }
}

@MainActor
private func makeSafeWKWebView(allowsJavaScript: Bool, isDark: Bool, coordinator: SafeWebViewCoordinator) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = allowsJavaScript
    let view = WKWebView(frame: .zero, configuration: config)
    view.navigationDelegate = coordinator
    #if os(macOS)
    view.setValue(false, forKey: "drawsBackground")
    #else
    view.isOpaque = false
    view.backgroundColor = isDark ? UIColor(red: 0x13/255, green: 0x14/255, blue: 0x11/255, alpha: 1) : UIColor(red: 0xFC/255, green: 0xF9/255, blue: 0xF4/255, alpha: 1)
    view.scrollView.backgroundColor = view.backgroundColor
    #endif
    return view
}

#if os(macOS)
private struct PlatformWebView: NSViewRepresentable {
    let html: String
    let allowsJavaScript: Bool
    let isDark: Bool

    func makeCoordinator() -> SafeWebViewCoordinator {
        SafeWebViewCoordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = makeSafeWKWebView(allowsJavaScript: allowsJavaScript, isDark: isDark, coordinator: context.coordinator)
        context.coordinator.lastLoadedHTML = html
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if context.coordinator.lastLoadedHTML != html {
            context.coordinator.lastLoadedHTML = html
            nsView.loadHTMLString(html, baseURL: nil)
        }
    }
}
#else
private struct PlatformWebView: UIViewRepresentable {
    let html: String
    let allowsJavaScript: Bool
    let isDark: Bool

    func makeCoordinator() -> SafeWebViewCoordinator {
        SafeWebViewCoordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let view = makeSafeWKWebView(allowsJavaScript: allowsJavaScript, isDark: isDark, coordinator: context.coordinator)
        context.coordinator.lastLoadedHTML = html
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastLoadedHTML != html {
            context.coordinator.lastLoadedHTML = html
            uiView.loadHTMLString(html, baseURL: nil)
        }
    }
}
#endif
