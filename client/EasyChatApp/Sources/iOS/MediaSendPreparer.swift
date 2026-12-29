import EasyChatDomain
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 准备完毕、等待统一发送的本地媒体/文件项（持有独立临时文件，发送或取消后由调用方负责清理）。
struct PreparedOutgoingMedia: Identifiable, Sendable {
    let id: UUID
    let fileURL: URL
    let fileName: String
    let mimeType: String
    let kind: MediaKind
    let sizeBytes: Int64
    let contentSHA256: String
    let assetLocalIdentifier: String?
    let sourceBookmarkData: Data?
    let cleanupDirectory: URL?

    init(
        id: UUID = UUID(),
        fileURL: URL,
        fileName: String,
        mimeType: String,
        kind: MediaKind,
        sizeBytes: Int64,
        contentSHA256: String,
        assetLocalIdentifier: String? = nil,
        sourceBookmarkData: Data? = nil,
        cleanupDirectory: URL? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.fileName = fileName
        self.mimeType = mimeType
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.contentSHA256 = contentSHA256
        self.assetLocalIdentifier = assetLocalIdentifier
        self.sourceBookmarkData = sourceBookmarkData
        self.cleanupDirectory = cleanupDirectory
    }

    func cleanup() {
        if let cleanupDirectory {
            try? FileManager.default.removeItem(at: cleanupDirectory)
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// 微信风格多选序号状态（有序去重、上限保护、取消中间项自动重排）。
struct MediaSelectionState: Equatable, Sendable {
    let maxCount: Int
    private(set) var orderedIDs: [String] = []

    init(maxCount: Int = 9) {
        self.maxCount = max(1, maxCount)
    }

    var count: Int { orderedIDs.count }
    var isEmpty: Bool { orderedIDs.isEmpty }

    func orderIndex(for id: String) -> Int? {
        orderedIDs.firstIndex(of: id).map { $0 + 1 }
    }

    func contains(_ id: String) -> Bool {
        orderedIDs.contains(id)
    }

    /// 切换选中状态；若达到上限且为新增选中，返回 `false` 供界面提示。
    @discardableResult
    mutating func toggle(_ id: String) -> Bool {
        if let existing = orderedIDs.firstIndex(of: id) {
            orderedIDs.remove(at: existing)
            return true
        }
        guard orderedIDs.count < maxCount else {
            return false
        }
        orderedIDs.append(id)
        return true
    }

    mutating func remove(_ id: String) {
        orderedIDs.removeAll { $0 == id }
    }

    mutating func prune(keeping validIDs: Set<String>) {
        orderedIDs.removeAll { !validIDs.contains($0) }
    }
}

/// 独立于主线程的媒体发送准备工具：图片原图/压缩编码、视频时长格式化、文件安全暂存与配额校验。
enum MediaSendPreparer {
    struct EncodedImage: Sendable {
        let data: Data
        let fileName: String
        let mimeType: String
    }

    static let standardMaxPixelSize: Int = 1600
    static let standardJPEGQuality: CGFloat = 0.78

    /// 根据是否勾选「原图」决定发送原始图片数据或生成聊天高清压缩图：
    /// - 勾选「原图」：保留原始字节与格式；
    /// - 未勾选「原图」：GIF 动图保持原样；其他静态图按长边 ≤ 1600px、JPEG 0.78 编码，若体积反而变大则保留原字节。
    nonisolated static func prepareImageData(
        rawData: Data,
        originalFileName: String?,
        contentType: UTType?,
        sendOriginal: Bool
    ) -> EncodedImage {
        let cleanOriginalName = sanitizedName(originalFileName)
        let detectedType = contentType
            ?? cleanOriginalName.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
        let originalExt = resolvedImageExtension(fileName: cleanOriginalName, contentType: detectedType)
        let originalMime = resolvedImageMimeType(extension: originalExt, contentType: detectedType)
        let fallbackOriginalName = cleanOriginalName ?? "IMG-\(Int(Date().timeIntervalSince1970)).\(originalExt)"

        if sendOriginal {
            return EncodedImage(data: rawData, fileName: fallbackOriginalName, mimeType: originalMime)
        }

        // GIF 动图直接保留原图，避免静帧化破坏动效
        if detectedType?.conforms(to: .gif) == true || originalExt == "gif" {
            return EncodedImage(data: rawData, fileName: fallbackOriginalName, mimeType: "image/gif")
        }

        if let compressed = compressStaticImage(
            rawData,
            maxPixelSize: standardMaxPixelSize,
            quality: standardJPEGQuality
        ), compressed.count < rawData.count {
            let stem = ((fallbackOriginalName as NSString).deletingPathExtension)
            let jpgName = (stem.isEmpty ? "IMG-\(Int(Date().timeIntervalSince1970))" : stem) + ".jpg"
            return EncodedImage(data: compressed, fileName: jpgName, mimeType: "image/jpeg")
        }

        return EncodedImage(data: rawData, fileName: fallbackOriginalName, mimeType: originalMime)
    }

    nonisolated static func compressStaticImage(
        _ rawData: Data,
        maxPixelSize: Int = standardMaxPixelSize,
        quality: CGFloat = standardJPEGQuality
    ) -> Data? {
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else {
            return nil
        }
        // 多帧图像（如 APNG/GIF）不强转单帧 JPEG
        if CGImageSourceGetCount(source) > 1 {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let encodeOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, cgImage, encodeOptions as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return output as Data
    }

    nonisolated static func formatVideoDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    nonisolated static func resolveMediaKind(for url: URL, preferredKind: MediaKind) -> (kind: MediaKind, mimeType: String) {
        let utType = UTType(filenameExtension: url.pathExtension)
        let resolvedKind: MediaKind
        if preferredKind == .document, let utType {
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
            resolvedKind = preferredKind
        }
        let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
        return (resolvedKind, mimeType)
    }

    private nonisolated static func sanitizedName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let base = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private nonisolated static func resolvedImageExtension(fileName: String?, contentType: UTType?) -> String {
        if let contentType {
            if contentType.conforms(to: .png) { return "png" }
            if contentType.conforms(to: .heic) { return "heic" }
            if contentType.conforms(to: .gif) { return "gif" }
            if contentType.conforms(to: .webP) { return "webp" }
            if contentType.conforms(to: .jpeg) { return "jpg" }
            if let ext = contentType.preferredFilenameExtension?.lowercased(), !ext.isEmpty {
                return ext
            }
        }
        if let fileName {
            let ext = (fileName as NSString).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        return "jpg"
    }

    private nonisolated static func resolvedImageMimeType(extension ext: String, contentType: UTType?) -> String {
        switch ext {
        case "png": return "image/png"
        case "heic", "heif": return "image/heic"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "jpg", "jpeg": return "image/jpeg"
        default:
            return contentType?.preferredMIMEType ?? "image/jpeg"
        }
    }
}
