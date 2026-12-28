import AVFoundation
import CoreGraphics
import EasyChatDomain
import Foundation
import ImageIO

/// 内存级媒体预览缩略图（仅驻留内存，绝不落盘明文缩略图）。
public struct MediaPreviewThumbnail: Sendable {
    public let cgImage: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double?

    public init(cgImage: CGImage, pixelWidth: Int, pixelHeight: Int, durationSeconds: Double? = nil) {
        self.cgImage = cgImage
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
    }
}

/// 安全的内存级图片缩略图与视频首帧缓存：
/// - 最多缓存 64 条，超限按插入顺序淘汰；
/// - 视频抽帧临时文件通过 `defer` 抽完立即物理删除，保证磁盘零明文留存。
public actor MediaThumbnailCache {
    public static let shared = MediaThumbnailCache()

    private let maxEntries = 64
    private let maxPixelSize = 480
    private var entries: [String: MediaPreviewThumbnail] = [:]
    private var insertionOrder: [String] = []
    private var inFlight: [String: Task<MediaPreviewThumbnail?, Never>] = [:]

    public init() {}

    public func cachedThumbnail(for key: String) -> MediaPreviewThumbnail? {
        entries[key]
    }

    public func clear() {
        entries.removeAll()
        insertionOrder.removeAll()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
    }

    /// 优先返回缓存或复用在途解码任务；若未命中则在后台从明文字节生成缩略图/视频封面并缓存。
    public func thumbnail(
        for record: AttachmentRecord,
        data: Data
    ) async -> MediaPreviewThumbnail? {
        let key = record.localRelativePath
        if let hit = entries[key] {
            return hit
        }
        if let running = inFlight[key] {
            return await running.value
        }

        let maxPixel = maxPixelSize
        let kind = record.kind
        let fileName = record.fileName

        let task = Task.detached(priority: .utility) { () -> MediaPreviewThumbnail? in
            switch kind {
            case .image:
                return Self.makeImageThumbnail(from: data, maxPixelSize: maxPixel)
            case .video:
                return await Self.makeVideoThumbnail(from: data, fileName: fileName, maxPixelSize: maxPixel)
            case .audio, .document:
                return nil
            }
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)

        if let result {
            store(result, for: key)
        }
        return result
    }

    private func store(_ value: MediaPreviewThumbnail, for key: String) {
        if entries[key] != nil {
            entries[key] = value
            return
        }
        if insertionOrder.count >= maxEntries, let oldest = insertionOrder.first {
            insertionOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        insertionOrder.append(key)
        entries[key] = value
    }

    private static func makeImageThumbnail(from data: Data, maxPixelSize: Int) -> MediaPreviewThumbnail? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return MediaPreviewThumbnail(
            cgImage: cgImage,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            durationSeconds: nil
        )
    }

    private static func makeVideoThumbnail(from data: Data, fileName: String, maxPixelSize: Int) async -> MediaPreviewThumbnail? {
        let ext = ((fileName as NSString).pathExtension).lowercased()
        let safeExt = ext.isEmpty ? "mp4" : ext
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-thumb-\(UUID().uuidString).\(safeExt)")
        do {
            try data.write(to: tempURL, options: .atomic)
        } catch {
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let asset = AVURLAsset(url: tempURL)
        var durationSeconds: Double?
        if let duration = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(duration)
            if secs.isFinite && secs > 0 {
                durationSeconds = secs
            }
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)

        let preferredTime = CMTime(seconds: 0.1, preferredTimescale: 600)
        let cgImage: CGImage?
        if let first = try? await generator.image(at: preferredTime).image {
            cgImage = first
        } else {
            cgImage = try? await generator.image(at: .zero).image
        }

        guard let cgImage else {
            return nil
        }
        return MediaPreviewThumbnail(
            cgImage: cgImage,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            durationSeconds: durationSeconds
        )
    }
}
