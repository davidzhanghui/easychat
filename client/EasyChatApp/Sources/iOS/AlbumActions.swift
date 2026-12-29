import Photos
import SwiftUI
import UIKit

/// 两个预览入口使用同一条保存路径。保存前自动核验本机相册是否已存在，避免重复保存；分享面板仅用于导出。
struct AlbumActions: View {
    @Environment(\.colorScheme) private var scheme
    let payload: AlbumMediaPayload
    let shareURL: URL?

    @Binding var saving: Bool
    @Binding var feedback: String?
    @State private var sharing = false
    @State private var failure: String?
    @State private var permissionDenied = false
    @State private var duplicatePrompt: DuplicatePrompt?

    private struct DuplicatePrompt {
        let title: String
        let message: String
        let contentSHA256: String
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                guard !saving else { return }
                saving = true
                feedback = nil
                Task { await checkAndSave() }
            } label: {
                HStack {
                    if saving {
                        ProgressView().tint(EasyChatTheme.onPrimaryContainer(scheme))
                        Text("正在保存…")
                    } else {
                        Label("保存到相册", systemImage: "square.and.arrow.down")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(saving)

            if let shareURL {
                Button {
                    sharing = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.medium))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .frame(width: 44, height: 44)
                        .background(EasyChatTheme.surfaceHigh(scheme), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(saving)
                .accessibilityLabel("分享或存储到文件")
                .sheet(isPresented: $sharing) { MediaShareSheet(url: shareURL) }
            }
        }
        .alert("保存失败", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0 { failure = nil } }
        )) {
            if permissionDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("前往设置") { UIApplication.shared.open(url) }
            }
            Button("知道了", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
        .alert(
            duplicatePrompt?.title ?? "相册中已存在",
            isPresented: Binding(
                get: { duplicatePrompt != nil },
                set: { if !$0 { duplicatePrompt = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {
                duplicatePrompt = nil
            }
            Button("仍要保存一份") {
                let sha = duplicatePrompt?.contentSHA256
                duplicatePrompt = nil
                guard !saving else { return }
                saving = true
                feedback = nil
                Task { await performSave(precomputedSHA256: sha) }
            }
        } message: {
            Text(duplicatePrompt?.message ?? "")
        }
    }

    private func checkAndSave() async {
        let sha = await Self.computeSHA256(for: payload)
        if let sha, !sha.isEmpty {
            let status = LocalExportLedger.shared.checkAlbumDuplicate(sha256: sha)
            if status.isDuplicate {
                saving = false
                duplicatePrompt = makeDuplicatePrompt(status: status, sha256: sha)
                return
            }
        }
        await performSave(precomputedSHA256: sha)
    }

    private func performSave(precomputedSHA256: String?) async {
        defer { saving = false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        permissionDenied = status == .denied
        guard status == .authorized || status == .limited else {
            failure = permissionDenied
                ? "请在系统设置中允许轻聊添加照片和视频。"
                : "此设备限制了向相册添加照片和视频。"
            return
        }
        do {
            let createdID = try await AlbumMediaSaver.save(payload)
            let sha: String?
            if let precomputedSHA256, !precomputedSHA256.isEmpty {
                sha = precomputedSHA256
            } else {
                sha = await Self.computeSHA256(for: payload)
            }
            if let sha, !sha.isEmpty {
                LocalExportLedger.shared.recordAlbumMedia(
                    sha256: sha,
                    assetLocalIdentifier: createdID,
                    source: .savedToAlbum
                )
            }
            feedback = payload.isVideo ? "视频已保存到相册" : "图片已保存到相册"
            UIAccessibility.post(notification: .announcement, argument: feedback)
        } catch {
            failure = error.localizedDescription
        }
    }

    private func makeDuplicatePrompt(status: LocalExportLedger.DuplicateStatus, sha256: String) -> DuplicatePrompt {
        let mediaLabel = payload.isVideo ? "视频" : "图片"
        switch status {
        case .existsConfirmed(let source, _):
            let msg = source == .sentFromAlbum
                ? "该\(mediaLabel)原本来自本机相册且仍在相册中，无需重复保存。"
                : "该\(mediaLabel)已存在于本机相册中，无需重复保存。"
            return DuplicatePrompt(title: "相册中已存在", message: msg, contentSHA256: sha256)
        case .previouslyRecorded(let source, _):
            let msg = source == .sentFromAlbum
                ? "该\(mediaLabel)原本来自本机相册，是否仍要再次保存到相册？"
                : "该\(mediaLabel)此前已保存到相册，是否仍要再次保存？"
            return DuplicatePrompt(title: "已保存过该\(mediaLabel)", message: msg, contentSHA256: sha256)
        case .notFound:
            return DuplicatePrompt(title: "相册中已存在", message: "", contentSHA256: sha256)
        }
    }

    private nonisolated static func computeSHA256(for payload: AlbumMediaPayload) async -> String? {
        await Task.detached(priority: .userInitiated) {
            switch payload {
            case .photo(let data, _):
                return LocalExportLedger.sha256Hex(for: data)
            case .video(let fileURL, _, _):
                return try? LocalExportLedger.sha256Hex(forFileURL: fileURL)
            }
        }.value
    }
}

/// 非图片/视频文件的「存储到文件」与「分享」操作栏：导出前先核验防重台账，避免重复保存到「文件」。
struct FileExportActions: View {
    @Environment(\.colorScheme) private var scheme
    let fileURL: URL
    let fileName: String
    @Binding var feedback: String?

    @State private var checking = false
    @State private var showExporter = false
    @State private var sharing = false
    @State private var pendingSHA256: String?
    @State private var duplicatePrompt: DuplicateFilePrompt?

    private struct DuplicateFilePrompt {
        let title: String
        let message: String
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                guard !checking else { return }
                checking = true
                feedback = nil
                Task { await checkBeforeExport() }
            } label: {
                HStack {
                    if checking {
                        ProgressView().tint(EasyChatTheme.onPrimaryContainer(scheme))
                        Text("正在检查…")
                    } else {
                        Label("存储到文件", systemImage: "folder.badge.plus")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(checking)

            Button {
                sharing = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.body.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .frame(width: 44, height: 44)
                    .background(EasyChatTheme.surfaceHigh(scheme), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分享文件")
            .sheet(isPresented: $sharing) { MediaShareSheet(url: fileURL) }
        }
        .alert(
            duplicatePrompt?.title ?? "文件已存在",
            isPresented: Binding(
                get: { duplicatePrompt != nil },
                set: { if !$0 { duplicatePrompt = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {
                duplicatePrompt = nil
            }
            Button("仍要另存一份") {
                duplicatePrompt = nil
                showExporter = true
            }
        } message: {
            Text(duplicatePrompt?.message ?? "")
        }
        .sheet(isPresented: $showExporter) {
            DocumentExportSheet(url: fileURL) { exportedURL in
                guard let exportedURL else { return }
                let sha = pendingSHA256
                let name = fileName
                Task {
                    let finalSHA: String?
                    if let sha, !sha.isEmpty {
                        finalSHA = sha
                    } else {
                        finalSHA = await Self.computeFileSHA256(url: fileURL)
                    }
                    if let finalSHA, !finalSHA.isEmpty {
                        let secured = exportedURL.startAccessingSecurityScopedResource()
                        defer { if secured { exportedURL.stopAccessingSecurityScopedResource() } }
                        let bookmark = LocalExportLedger.makeBookmark(for: exportedURL)
                        LocalExportLedger.shared.recordExportedFile(
                            sha256: finalSHA,
                            fileName: exportedURL.lastPathComponent.isEmpty ? name : exportedURL.lastPathComponent,
                            bookmarkData: bookmark,
                            source: .exportedToFiles
                        )
                    }
                    feedback = "文件已存储"
                    UIAccessibility.post(notification: .announcement, argument: feedback)
                }
            }
        }
    }

    private func checkBeforeExport() async {
        defer { checking = false }
        let sha = await Self.computeFileSHA256(url: fileURL)
        pendingSHA256 = sha
        if let sha, !sha.isEmpty {
            let status = LocalExportLedger.shared.checkFileDuplicate(sha256: sha)
            if status.isDuplicate {
                duplicatePrompt = makePrompt(status: status)
                return
            }
        }
        showExporter = true
    }

    private func makePrompt(status: LocalExportLedger.DuplicateStatus) -> DuplicateFilePrompt {
        switch status {
        case .existsConfirmed(let source, let detail):
            let nameNote = detail.map { "（\($0)）" } ?? ""
            let msg = source == .sentFromFiles
                ? "该文件原本来自本机「文件」且仍在原位置\(nameNote)，无需重复保存。"
                : "该文件已存在于「文件」中\(nameNote)，无需重复保存。"
            return DuplicateFilePrompt(title: "文件已存在", message: msg)
        case .previouslyRecorded(let source, let detail):
            let nameNote = detail.map { "（\($0)）" } ?? ""
            let msg = source == .sentFromFiles
                ? "该文件原本来自本机「文件」\(nameNote)，是否仍要再存一份？"
                : "该文件此前已保存到「文件」\(nameNote)，是否仍要再存一份？"
            return DuplicateFilePrompt(title: "已保存过该文件", message: msg)
        case .notFound:
            return DuplicateFilePrompt(title: "文件已存在", message: "")
        }
    }

    private nonisolated static func computeFileSHA256(url: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            try? LocalExportLedger.sha256Hex(forFileURL: url)
        }.value
    }
}

private struct MediaShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.excludedActivityTypes = [.saveToCameraRoll]
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
