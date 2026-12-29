import EasyChatDomain
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 已从系统「文件」选好但尚未发送的暂存文件条目。
struct StagedImportFile: Identifiable, Sendable {
    let id: UUID
    let tempURL: URL
    let cleanupDirectory: URL
    let fileName: String
    let mimeType: String
    let kind: MediaKind
    let sizeBytes: Int64
    let quotaError: String?
    let contentSHA256: String
    let sourceBookmarkData: Data?

    var isValid: Bool { quotaError == nil }

    func toPreparedMedia() -> PreparedOutgoingMedia {
        PreparedOutgoingMedia(
            id: id,
            fileURL: tempURL,
            fileName: fileName,
            mimeType: mimeType,
            kind: kind,
            sizeBytes: sizeBytes,
            contentSHA256: contentSHA256,
            assetLocalIdentifier: nil,
            sourceBookmarkData: sourceBookmarkData,
            cleanupDirectory: cleanupDirectory
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: cleanupDirectory)
    }

    /// 在后台将用户从「文件」选中的安全作用域文件安全拷贝至临时目录，并校验配额与计算内容指纹。
    nonisolated static func stage(from urls: [URL], preferredKind: MediaKind) async -> (staged: [StagedImportFile], failures: [String]) {
        await Task.detached(priority: .userInitiated) {
            var staged: [StagedImportFile] = []
            var failures: [String] = []
            let fm = FileManager.default

            for url in urls {
                let secured = url.startAccessingSecurityScopedResource()
                defer { if secured { url.stopAccessingSecurityScopedResource() } }

                let fileName = url.lastPathComponent.isEmpty ? "EasyChat-File" : url.lastPathComponent
                let resolved = MediaSendPreparer.resolveMediaKind(for: url, preferredKind: preferredKind)
                let bookmark = LocalExportLedger.makeBookmark(for: url)

                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                    if values.isDirectory == true {
                        failures.append("\(fileName)（暂不支持直接发送文件夹）")
                        continue
                    }
                    let tempDir = fm.temporaryDirectory
                        .appendingPathComponent("easychat-staged-\(UUID().uuidString)", isDirectory: true)
                    let tempURL = tempDir.appendingPathComponent(fileName)
                    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

                    do {
                        try fm.copyItem(at: url, to: tempURL)
                        let attrs = try fm.attributesOfItem(atPath: tempURL.path)
                        let sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? Int64(values.fileSize ?? 0)
                        let quotaError: String?
                        do {
                            _ = try validateMediaQuota(kind: resolved.kind, sizeBytes: sizeBytes)
                            quotaError = nil
                        } catch {
                            if sizeBytes <= 0 {
                                quotaError = "文件为空，无法发送"
                            } else {
                                quotaError = "超出上限（最大 \(formatByteSize(resolved.kind.maxAllowedBytes))）"
                            }
                        }
                        let hash = quotaError == nil ? ((try? LocalExportLedger.sha256Hex(forFileURL: tempURL)) ?? "") : ""
                        staged.append(StagedImportFile(
                            id: UUID(),
                            tempURL: tempURL,
                            cleanupDirectory: tempDir,
                            fileName: fileName,
                            mimeType: resolved.mimeType,
                            kind: resolved.kind,
                            sizeBytes: sizeBytes,
                            quotaError: quotaError,
                            contentSHA256: hash,
                            sourceBookmarkData: bookmark
                        ))
                    } catch {
                        try? fm.removeItem(at: tempDir)
                        failures.append("\(fileName)（\(error.localizedDescription)）")
                    }
                } catch {
                    failures.append("\(fileName)（\(error.localizedDescription)）")
                }
            }

            return (staged, failures)
        }.value
    }
}

/// 文件多选确认发送 Sheet：选好文件后先核对列表、大小与限额，点击「发送」后再统一加密发送。
struct PendingFilesConfirmSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var files: [StagedImportFile]
    let onCancel: () -> Void
    let onSend: ([PreparedOutgoingMedia]) -> Void

    private var sendableFiles: [StagedImportFile] {
        files.filter(\.isValid)
    }

    private var totalSendableBytes: Int64 {
        sendableFiles.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if files.isEmpty {
                    ContentUnavailableView("未选择文件", systemImage: "doc")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(files) { file in
                            HStack(spacing: 12) {
                                Image(systemName: iconName(for: file))
                                    .font(.title3)
                                    .foregroundStyle(file.isValid ? EasyChatTheme.primary(scheme) : EasyChatTheme.danger(scheme))
                                    .frame(width: 38, height: 38)
                                    .background(
                                        (file.isValid ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.dangerContainer(scheme)),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.fileName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    HStack(spacing: 6) {
                                        Text("\(fileExtensionBadge(file.fileName)) · \(formatByteSize(file.sizeBytes))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                        if let quotaError = file.quotaError {
                                            Text(quotaError)
                                                .font(.caption)
                                                .foregroundStyle(EasyChatTheme.danger(scheme))
                                        }
                                    }
                                }

                                Spacer(minLength: 4)

                                Button {
                                    remove(file)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.body)
                                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                        .frame(width: 32, height: 32)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("移除 \(file.fileName)")
                            }
                            .listRowBackground(EasyChatTheme.card(scheme))
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }

                Divider().overlay(EasyChatTheme.outline(scheme))

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("共 \(sendableFiles.count) 个可发送文件")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("总大小 \(formatByteSize(totalSendableBytes)) · 端到端加密")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    Spacer()
                    Button {
                        let invalid = files.filter { !$0.isValid }
                        invalid.forEach { $0.cleanup() }
                        let prepared = sendableFiles.map { $0.toPreparedMedia() }
                        files = []
                        onSend(prepared)
                    } label: {
                        Text(sendableFiles.isEmpty ? "发送" : "发送 (\(sendableFiles.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(
                                sendableFiles.isEmpty
                                    ? EasyChatTheme.textSecondary(scheme)
                                    : EasyChatTheme.onPrimaryContainer(scheme)
                            )
                            .padding(.horizontal, 20)
                            .frame(minHeight: 42)
                            .background(
                                sendableFiles.isEmpty
                                    ? EasyChatTheme.surfaceHigh(scheme)
                                    : EasyChatTheme.primaryContainer(scheme),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(sendableFiles.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(EasyChatTheme.surfaceLow(scheme))
            }
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("确认发送文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        files.forEach { $0.cleanup() }
                        files = []
                        onCancel()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func remove(_ file: StagedImportFile) {
        file.cleanup()
        files.removeAll { $0.id == file.id }
        if files.isEmpty {
            onCancel()
        }
    }

    private func iconName(for file: StagedImportFile) -> String {
        switch file.kind {
        case .image: return "photo.fill"
        case .video: return "video.fill"
        case .audio: return "waveform"
        case .document: return "doc.fill"
        }
    }
}

/// 原生「存储到文件」导出器（带导出结果回调，便于将目标路径书签记入防重台账）。
struct DocumentExportSheet: UIViewControllerRepresentable {
    let url: URL
    let onComplete: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: (URL?) -> Void
        init(onComplete: @escaping (URL?) -> Void) {
            self.onComplete = onComplete
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onComplete(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onComplete(nil)
        }
    }
}
