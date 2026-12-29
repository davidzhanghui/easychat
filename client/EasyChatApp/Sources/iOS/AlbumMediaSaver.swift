import Foundation
import Photos
import UniformTypeIdentifiers

enum AlbumMediaPayload: Sendable {
    case photo(data: Data, fileName: String?)
    case video(fileURL: URL, fileName: String?, mimeType: String?)

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }
}

/// 独立于 `@MainActor` 的相册写入器：
/// - `PHPhotoLibrary.performChanges` 在后台串行队列调用 `changeBlock`，必须在 `nonisolated` 上下文中构建闭包，
///   避免 Swift 6 自动注入主线程执行器断言导致真机卡死/崩溃；
/// - 视频必须通过带有效扩展名的本地 `fileURL`（`shouldMoveFile = false`）写入，避免内存 `Data` 写入触发
///   `PHPhotosErrorDomain 3300/3302` 以及大视频内存翻倍；
/// - 写入成功后返回新创建资源的 `localIdentifier`，供本机防重台账做精确核验。
enum AlbumMediaSaver {
    enum ResourcePayload: Equatable, Sendable {
        case photoData(Data)
        case videoFile(URL, shouldMoveFile: Bool)
    }

    struct ResourceSpec: Equatable, Sendable {
        let resourceType: PHAssetResourceType
        let payload: ResourcePayload
        let originalFilename: String?
    }

    struct PreparedVideoFile: Equatable, Sendable {
        let url: URL
        let originalFilename: String
        let cleanupDirectory: URL?
    }

    typealias ChangeExecutor = @Sendable (@escaping @Sendable () -> Void) async throws -> Void
    typealias ResourceWriter = @Sendable (ResourceSpec) -> String?

    @discardableResult
    nonisolated static func save(_ payload: AlbumMediaPayload) async throws -> String? {
        try await save(
            payload,
            executeChanges: { changeBlock in
                try await PHPhotoLibrary.shared().performChanges {
                    changeBlock()
                }
            },
            writeResource: { spec in
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                if let originalFilename = spec.originalFilename, !originalFilename.isEmpty {
                    options.originalFilename = originalFilename
                }
                switch spec.payload {
                case .photoData(let data):
                    request.addResource(with: spec.resourceType, data: data, options: options)
                case .videoFile(let fileURL, let shouldMoveFile):
                    options.shouldMoveFile = shouldMoveFile
                    request.addResource(with: spec.resourceType, fileURL: fileURL, options: options)
                }
                return request.placeholderForCreatedAsset?.localIdentifier
            }
        )
    }

    @discardableResult
    nonisolated static func save(
        _ payload: AlbumMediaPayload,
        executeChanges: ChangeExecutor,
        writeResource: @escaping ResourceWriter
    ) async throws -> String? {
        let createdID = LockedIdentifierBox()
        switch payload {
        case .photo(let data, let fileName):
            let spec = ResourceSpec(
                resourceType: .photo,
                payload: .photoData(data),
                originalFilename: sanitizedFilename(fileName)
            )
            try await executeChanges {
                createdID.value = writeResource(spec)
            }
            return createdID.value

        case .video(let fileURL, let fileName, let mimeType):
            let prepared = try prepareVideoFile(from: fileURL, fileName: fileName, mimeType: mimeType)
            defer {
                if let cleanupDirectory = prepared.cleanupDirectory {
                    try? FileManager.default.removeItem(at: cleanupDirectory)
                }
            }
            let spec = ResourceSpec(
                resourceType: .video,
                payload: .videoFile(prepared.url, shouldMoveFile: false),
                originalFilename: prepared.originalFilename
            )
            try await executeChanges {
                createdID.value = writeResource(spec)
            }
            return createdID.value
        }
    }

    /// 核验指定 `localIdentifier` 是否仍存在于系统相册中：
    /// - 具备相册读取权限时返回 `.some(true/false)`；
    /// - 仅授权添加或未授权读取时返回 `nil`（系统不允许查询）。
    nonisolated static func checkAssetExistsInLibrary(localIdentifier: String) -> Bool? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return nil
        }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        return result.count > 0
    }

    nonisolated static func prepareVideoFile(
        from fileURL: URL,
        fileName: String?,
        mimeType: String?
    ) throws -> PreparedVideoFile {
        let preferredName = sanitizedFilename(fileName)
        let currentExt = fileURL.pathExtension.lowercased()

        if isRecognizedVideoExtension(currentExt) {
            let finalOriginalName = ensureVideoFilename(preferredName ?? fileURL.lastPathComponent, fallbackExtension: currentExt)
            return PreparedVideoFile(
                url: fileURL,
                originalFilename: finalOriginalName,
                cleanupDirectory: nil
            )
        }

        let targetExt = inferredVideoExtension(fileName: preferredName, mimeType: mimeType)
        let finalOriginalName = ensureVideoFilename(preferredName ?? fileURL.lastPathComponent, fallbackExtension: targetExt)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-album-\(UUID().uuidString)", isDirectory: true)
        let tempURL = tempDir.appendingPathComponent(finalOriginalName)

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fileURL, to: tempURL)
            return PreparedVideoFile(
                url: tempURL,
                originalFilename: finalOriginalName,
                cleanupDirectory: tempDir
            )
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    nonisolated static func inferredVideoExtension(fileName: String?, mimeType: String?) -> String {
        if let fileName {
            let ext = (fileName as NSString).pathExtension.lowercased()
            if isRecognizedVideoExtension(ext) {
                return ext
            }
        }
        if let mimeType {
            let normalized = mimeType.lowercased().split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            if let utType = UTType(mimeType: normalized),
               utType.conforms(to: .movie),
               let ext = utType.preferredFilenameExtension?.lowercased(),
               !ext.isEmpty {
                return ext
            }
            if normalized == "video/quicktime" { return "mov" }
            if normalized == "video/x-m4v" { return "m4v" }
        }
        return "mp4"
    }

    private nonisolated static func isRecognizedVideoExtension(_ ext: String) -> Bool {
        guard !ext.isEmpty else { return false }
        if ["mp4", "mov", "m4v"].contains(ext) {
            return true
        }
        if let utType = UTType(filenameExtension: ext) {
            return utType.conforms(to: .movie)
        }
        return false
    }

    private nonisolated static func sanitizedFilename(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let base = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private nonisolated static func ensureVideoFilename(_ name: String, fallbackExtension: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if isRecognizedVideoExtension(ext) {
            return name
        }
        let stem = name.isEmpty ? "EasyChat-Video" : name
        return "\(stem).\(fallbackExtension)"
    }
}

private final class LockedIdentifierBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?

    var value: String? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
