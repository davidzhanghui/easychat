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

    public init(store: AppStore, message: ChatMessage) {
        self.store = store
        self.message = message
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 图片主画布（跟随 Warm Linen / Dark Charcoal 主题，不再与整体割裂）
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
                    } else if let loadError {
                        VStack(spacing: 12) {
                            Image(systemName: "photo.badge.exclamationmark")
                                .font(.system(size: 38))
                                .foregroundStyle(EasyChatTheme.danger(scheme))
                            Text(loadError)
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

                Divider().overlay(EasyChatTheme.outline(scheme))

                // 底部元信息与操作栏（对齐 Stitch MediaPreviewMobile & MediaPreviewDesktop）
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

                        // 缩放控制胶囊（同时照顾 macOS 鼠标与 iOS 触控）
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

                    if let actionMessage {
                        Text(actionMessage)
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.sage(scheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack(spacing: 10) {
                        #if os(macOS)
                        Button {
                            saveImageOnMacOS()
                        } label: {
                            Label("保存原图至系统文件", systemImage: "square.and.arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .foregroundStyle(imageData == nil ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                                .background(
                                    imageData == nil ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(imageData == nil)
                        #else
                        if let exportTempURL {
                            ShareLink(item: exportTempURL) {
                                Label("保存原图至相册或文件", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Label("保存原图至相册或文件", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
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
                        .accessibilityLabel("从本机永久删除此图片")
                        .help("从本机永久删除此图片")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(EasyChatTheme.surfaceLow(scheme))
            }
            .navigationTitle(message.content.attachment?.fileName ?? "图片预览")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .automatic) {
                    LocalStatusPill("原图已存本机", compact: true)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 520)
        #endif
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
            defer { isLoading = false }
            guard let att = message.content.attachment else {
                loadError = "未找到图片附件信息"
                return
            }
            guard let data = await store.loadAttachmentBytes(for: att) else {
                loadError = "无法从本机加密库读取并解密该图片"
                return
            }
            imageData = data
            pixelSize = extractPixelSize(from: data)
            #if os(iOS)
            exportTempURL = writeTempShareFile(data: data, fileName: att.fileName)
            #endif
        }
        .onDisappear {
            if let exportTempURL {
                try? FileManager.default.removeItem(at: exportTempURL)
                self.exportTempURL = nil
            }
        }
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
        return (w, h)
    }

    #if os(macOS)
    private func saveImageOnMacOS() {
        guard let data = imageData else { return }
        let fileName = message.content.attachment?.fileName ?? "EasyChat-Image.jpg"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        panel.prompt = "保存原图"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            actionMessage = "已保存原图至：\(url.lastPathComponent)"
        } catch {
            actionMessage = "保存失败：\(error.localizedDescription)"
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
