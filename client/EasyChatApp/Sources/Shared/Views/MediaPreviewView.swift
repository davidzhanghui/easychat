import EasyChatDomain
import ImageIO
import SwiftUI

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Stitch「图片大图预览」视图（明暗主题一体、双指/双击/按钮缩放与拖拽、原图导出保存、单条本地删除）。
public struct MediaPreviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    let message: ChatMessage

    @State private var imageData: Data?
    @State private var pixelSize: (Int, Int)?
    @State private var exportTempURL: URL?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var showConfirmDelete = false
    @State private var actionMessage: String?
    #if os(iOS)
    @State private var saving = false
    #endif

    public init(store: AppStore, message: ChatMessage) {
        self.store = store
        self.message = message
    }

    public var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            macTopBar
            Divider().overlay(EasyChatTheme.outline(scheme))
            imageCanvas
                .overlay(alignment: .top) {
                    StatusToastOverlay(message: $actionMessage)
                }
        }
        .background(EasyChatTheme.background(scheme))
        .frame(minWidth: 620, minHeight: 520)
        .alert("从本机永久删除这张图片？", isPresented: $showConfirmDelete) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let id = message.msgID
                Task {
                    await store.deleteLocalMessage(msgID: id)
                    dismiss()
                }
            }
        } message: {
            Text("服务端无图片副本，从本机加密库删除后无法恢复。")
        }
        .task {
            await loadImage()
        }
        #else
        NavigationStack {
            VStack(spacing: 0) {
                imageCanvas

                Divider().overlay(EasyChatTheme.outline(scheme))

                // 底部元信息与操作栏（iOS 保持不变）
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        if let att = message.content.attachment {
                            let dimText = pixelSize.map { "\($0.0) × \($0.1) · " } ?? ""
                            Text("\(dimText)\(formatByteSize(att.sizeBytes)) · 原图")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .lineLimit(1)
                        }
                        Spacer()
                        zoomControlPill
                    }

                    HStack(spacing: 10) {
                        if let imageData {
                            AlbumActions(
                                payload: .photo(data: imageData, fileName: message.content.attachment?.fileName),
                                shareURL: exportTempURL,
                                saving: $saving,
                                feedback: $actionMessage
                            )
                        }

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
                        .disabled(saving)
                        .accessibilityLabel("从本机永久删除此图片")
                        .help("从本机永久删除此图片")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(EasyChatTheme.surfaceLow(scheme))
            }
            .navigationTitle(message.content.attachment?.fileName ?? "图片预览")
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .top) {
                StatusToastOverlay(message: $actionMessage).fixedSize(horizontal: false, vertical: true)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .automatic) {
                    LocalStatusPill("原图已存本机", compact: true)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .alert("从本机永久删除这张图片？", isPresented: $showConfirmDelete) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let id = message.msgID
                Task {
                    await store.deleteLocalMessage(msgID: id)
                    dismiss()
                }
            }
        } message: {
            Text("服务端无图片副本，从本机加密库删除后无法恢复。")
        }
        .task {
            await loadImage()
        }
        .onDisappear {
            if let exportTempURL {
                try? FileManager.default.removeItem(at: exportTempURL)
                self.exportTempURL = nil
            }
        }
        #endif
    }

    #if os(macOS)
    private var macTopBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: message.content.attachment?.fileName ?? L("图片预览", locale: locale))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let att = message.content.attachment {
                    let dimText = pixelSize.map { "\($0.0) × \($0.1) · " } ?? ""
                    Text(verbatim: "\(dimText)\(formatByteSize(att.sizeBytes)) · \(L("原图", locale: locale))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                zoomControlPill

                Button {
                    saveImageOnMacOS()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(imageData == nil ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                        .frame(width: 32, height: 32)
                        .background(
                            imageData == nil ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(imageData == nil)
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
                .accessibilityLabel("从本机永久删除此图片")
                .help("从本机永久删除此图片")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(EasyChatTheme.surfaceLow(scheme))
    }
    #endif

    private var zoomControlPill: some View {
        HStack(spacing: 6) {
            Button {
                adjustZoom(delta: -0.5)
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(scale <= 1.01)
            .accessibilityLabel("缩小图片")

            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    resetZoom()
                }
            } label: {
                Text("\(Int((scale * 100).rounded()))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 38)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("重置缩放比例")

            Button {
                adjustZoom(delta: 0.5)
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(scale >= 3.99)
            .accessibilityLabel("放大图片")
        }
        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(EasyChatTheme.surface(scheme), in: Capsule())
    }

    private var imageCanvas: some View {
        ZStack {
            EasyChatTheme.background(scheme)

            if let data = imageData, let rendered = makePlatformImage(from: data) {
                rendered
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: scale > 1.01 ? 0 : 16, style: .continuous))
                    .scaleEffect(scale)
                    .offset(offset)
                    .padding(scale > 1.01 ? 0 : 16)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { val in
                                scale = max(1, min(lastScale * val, 4))
                            }
                            .onEnded { _ in
                                if scale < 1.05 {
                                    resetZoom()
                                } else {
                                    lastScale = scale
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { val in
                                guard scale > 1.01 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + val.translation.width,
                                    height: lastOffset.height + val.translation.height
                                )
                            }
                            .onEnded { _ in
                                lastOffset = offset
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            if scale > 1.2 {
                                resetZoom()
                            } else {
                                scale = 2.4
                                lastScale = 2.4
                            }
                        }
                    }
                    #if os(macOS)
                    .contextMenu {
                        Button {
                            saveImageOnMacOS()
                        } label: {
                            Label("另存为", systemImage: "square.and.arrow.down")
                        }
                        Button(role: .destructive) {
                            showConfirmDelete = true
                        } label: {
                            Label("删除本地记录", systemImage: "trash")
                        }
                    }
                    #endif
            } else if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 38))
                        .foregroundStyle(EasyChatTheme.danger(scheme))
                    Text(verbatim: loadError)
                        .font(.subheadline)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            } else if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在从本机加密库解密原图…")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 38))
                        .foregroundStyle(EasyChatTheme.danger(scheme))
                    Text("无法解码该图片")
                        .font(.subheadline)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func loadImage() async {
        defer { isLoading = false }
        guard let att = message.content.attachment else {
            loadError = L("未找到图片附件信息", locale: locale)
            return
        }
        guard let data = await store.loadAttachmentBytes(for: att) else {
            loadError = L("无法从本机加密库读取并解密该图片", locale: locale)
            return
        }
        guard !Task.isCancelled else { return }
        imageData = data
        pixelSize = extractPixelSize(from: data)
        #if os(iOS)
        exportTempURL = writeTempShareFile(data: data, fileName: att.fileName)
        #endif
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }

    private func adjustZoom(delta: CGFloat) {
        withAnimation(.easeOut(duration: 0.16)) {
            let next = max(1.0, min(4.0, scale + delta))
            scale = next
            lastScale = next
            if next <= 1.01 {
                offset = .zero
                lastOffset = .zero
            }
        }
    }

    private func extractPixelSize(from data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        // EXIF 5/6/7/8 表示 90°/270° 旋转（如竖拍原图），展示宽高需对调
        if (5...8).contains(orientation) {
            return (h, w)
        }
        return (w, h)
    }

    #if os(macOS)
    private func saveImageOnMacOS() {
        guard let data = imageData else { return }
        let fileName = message.content.attachment?.fileName ?? "EasyChat-Image.jpg"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        panel.prompt = L("保存原图", locale: locale)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            actionMessage = LF("已保存原图至：%@", locale: locale, url.lastPathComponent)
        } catch {
            actionMessage = LF("保存失败：%@", locale: locale, error.localizedDescription)
        }
    }
    #else
    private func writeTempShareFile(data: Data, fileName: String) -> URL? {
        let safe = (fileName as NSString).lastPathComponent
        let name = safe.isEmpty ? "EasyChat-Image.jpg" : safe
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-share-\(UUID().uuidString)-\(name)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
    #endif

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
