import AVKit
import EasyChatDomain
import SwiftUI

/// Stitch「视频与文档预览」视图（支持 AVKit 视频播放与文本/Markdown 预览）。
public struct FilePreviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    let message: ChatMessage

    @State private var tempFileURL: URL?
    @State private var textPreview: String?
    @State private var player: AVPlayer?

    public init(store: AppStore, message: ChatMessage) {
        self.store = store
        self.message = message
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let att = message.content.attachment {
                    HStack {
                        Image(systemName: att.kind == .video ? "video.fill" : "doc.text.fill")
                            .font(.title2)
                            .foregroundStyle(EasyChatTheme.primary(scheme))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(att.fileName)
                                .font(.headline)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Text("\(fileExtensionBadge(att.fileName)) · \(formatByteSize(att.sizeBytes)) · 已加密存于本机")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                        Spacer()
                        LocalStatusPill("云端 0 B")
                    }
                    .padding()
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal)

                    if att.kind == .video, let player {
                        VideoPlayer(player: player)
                            .frame(minHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .padding(.horizontal)
                    } else if let textPreview {
                        ScrollView {
                            Text(textPreview)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "doc.viewfinder")
                                .font(.system(size: 40))
                                .foregroundStyle(EasyChatTheme.primaryContainer(scheme))
                            Text("文件已从本机加密库解密就绪")
                                .font(.subheadline.weight(.medium))
                            Text("关闭预览后将自动销毁临时解密副本。")
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.top, 12)
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("文件预览")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .frame(minWidth: 540, minHeight: 440)
        .task {
            guard let att = message.content.attachment,
                  let data = await store.loadAttachmentBytes(for: att) else { return }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("easychat-preview-\(UUID().uuidString)-\(att.fileName)")
            try? data.write(to: tempURL, options: .atomic)
            self.tempFileURL = tempURL

            if att.kind == .video {
                self.player = AVPlayer(url: tempURL)
            } else if let str = String(data: data, encoding: .utf8), str.count < 200_000 {
                self.textPreview = str
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            // 预览结束立即清除临时解密文件，保证磁盘零明文留存
            if let tempFileURL {
                try? FileManager.default.removeItem(at: tempFileURL)
            }
        }
    }
}
