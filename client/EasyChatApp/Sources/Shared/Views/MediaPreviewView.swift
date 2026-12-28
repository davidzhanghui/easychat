import EasyChatDomain
import SwiftUI

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Stitch「图片大图预览」视图。
public struct MediaPreviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    let message: ChatMessage

    @State private var imageData: Data?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var scale: CGFloat = 1.0

    public init(store: AppStore, message: ChatMessage) {
        self.store = store
        self.message = message
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let data = imageData, let rendered = makePlatformImage(from: data) {
                    rendered
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { val in scale = max(1, min(val, 4)) }
                                .onEnded { _ in if scale < 1.05 { scale = 1 } }
                        )
                } else if let loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.85))
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                } else if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("正在从本机加密库解密图片…")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("无法解码该图片")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .navigationTitle(message.content.attachment?.fileName ?? "图片预览")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .automatic) {
                    if let att = message.content.attachment {
                        Text(formatByteSize(att.sizeBytes))
                            .font(.caption.monospacedDigit())
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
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
