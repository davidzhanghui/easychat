import CryptoKit
import Foundation

/// 本机已导出 / 来源媒体与文件的防重台账（仅存本机 Application Support，不上传服务端）。
/// - 通过内容 `SHA-256` 关联跨消息/同文件去重（同时兼容本机发出与对端接收）；
/// - 相册媒体同时记录 `PHAsset.localIdentifier`，具备读取权限时可实时核验是否仍存在（若用户已手动删除则自动放行重存）；
/// - 文件 App 导出/来源同时记录 security-scoped bookmark，在系统允许访问时核验文件是否仍在原位置。
final class LocalExportLedger: @unchecked Sendable {
    enum Source: String, Codable, Sendable, Equatable {
        case sentFromAlbum
        case savedToAlbum
        case sentFromFiles
        case exportedToFiles
    }

    struct AlbumEntry: Codable, Sendable, Equatable {
        let sha256: String
        var assetLocalIdentifiers: [String]
        var source: Source
        var updatedAt: Date
    }

    struct FileEntry: Codable, Sendable, Equatable {
        let sha256: String
        var fileName: String
        var bookmarkData: Data?
        var source: Source
        var updatedAt: Date
    }

    enum DuplicateStatus: Sendable, Equatable {
        case notFound
        case existsConfirmed(source: Source, detail: String?)
        case previouslyRecorded(source: Source, detail: String?)

        var isDuplicate: Bool {
            if case .notFound = self { return false }
            return true
        }
    }

    private struct StoreModel: Codable {
        var albumByHash: [String: AlbumEntry] = [:]
        var fileByHash: [String: FileEntry] = [:]
    }

    typealias AlbumExistenceChecker = @Sendable (String) -> Bool?
    typealias BookmarkExistenceChecker = @Sendable (Data) -> BookmarkCheckResult

    enum BookmarkCheckResult: Sendable, Equatable {
        case exists(fileName: String?)
        case missing
        case unknown
    }

    static let shared = LocalExportLedger(
        storageURL: defaultStorageURL(),
        albumChecker: { AlbumMediaSaver.checkAssetExistsInLibrary(localIdentifier: $0) },
        bookmarkChecker: { LocalExportLedger.defaultCheckBookmark($0) }
    )

    private let lock = NSLock()
    private let storageURL: URL
    private let albumChecker: AlbumExistenceChecker
    private let bookmarkChecker: BookmarkExistenceChecker
    private var model: StoreModel

    init(
        storageURL: URL,
        albumChecker: @escaping AlbumExistenceChecker,
        bookmarkChecker: @escaping BookmarkExistenceChecker = { LocalExportLedger.defaultCheckBookmark($0) }
    ) {
        self.storageURL = storageURL
        self.albumChecker = albumChecker
        self.bookmarkChecker = bookmarkChecker
        self.model = Self.loadModel(from: storageURL)
    }

    // MARK: - 内容指纹计算（支持大文件流式分块，零 OOM）

    nonisolated static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha256Hex(forFileURL url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 512 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func makeBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    // MARK: - 相册防重记录与核验

    func recordAlbumMedia(sha256: String, assetLocalIdentifier: String?, source: Source) {
        guard !sha256.isEmpty else { return }
        lock.withLock {
            var entry = model.albumByHash[sha256] ?? AlbumEntry(
                sha256: sha256,
                assetLocalIdentifiers: [],
                source: source,
                updatedAt: Date()
            )
            if let assetLocalIdentifier, !assetLocalIdentifier.isEmpty,
               !entry.assetLocalIdentifiers.contains(assetLocalIdentifier) {
                entry.assetLocalIdentifiers.append(assetLocalIdentifier)
            }
            // 若记录此前来自本机相册，保留更具体的来源说明；否则更新最新来源
            if entry.source != .sentFromAlbum || source == .savedToAlbum {
                entry.source = source
            }
            entry.updatedAt = Date()
            model.albumByHash[sha256] = entry
            persistLocked()
        }
    }

    func checkAlbumDuplicate(sha256: String) -> DuplicateStatus {
        guard !sha256.isEmpty else { return .notFound }
        let entry: AlbumEntry? = lock.withLock { model.albumByHash[sha256] }
        guard let entry else { return .notFound }

        if entry.assetLocalIdentifiers.isEmpty {
            return .previouslyRecorded(source: entry.source, detail: nil)
        }

        var checkedAny = false
        var liveIDs: [String] = []
        var sawUnknown = false

        for id in entry.assetLocalIdentifiers {
            if let exists = albumChecker(id) {
                checkedAny = true
                if exists {
                    liveIDs.append(id)
                }
            } else {
                sawUnknown = true
                liveIDs.append(id)
            }
        }

        if checkedAny && !sawUnknown {
            if !liveIDs.isEmpty {
                if liveIDs != entry.assetLocalIdentifiers {
                    updateAlbumIdentifiers(sha256: sha256, liveIDs: liveIDs)
                }
                return .existsConfirmed(source: entry.source, detail: nil)
            } else {
                // 所有关联相册条目都已确认被用户删除，自动清理旧记录并放行重新保存
                removeAlbumRecord(sha256: sha256)
                return .notFound
            }
        }

        return .previouslyRecorded(source: entry.source, detail: nil)
    }

    // MARK: - 文件 App 防重记录与核验

    func recordExportedFile(sha256: String, fileName: String, bookmarkData: Data?, source: Source) {
        guard !sha256.isEmpty else { return }
        lock.withLock {
            let cleanName = (fileName as NSString).lastPathComponent
            let existing = model.fileByHash[sha256]
            let entry = FileEntry(
                sha256: sha256,
                fileName: cleanName.isEmpty ? (existing?.fileName ?? "文件") : cleanName,
                bookmarkData: bookmarkData ?? existing?.bookmarkData,
                source: source,
                updatedAt: Date()
            )
            model.fileByHash[sha256] = entry
            persistLocked()
        }
    }

    func checkFileDuplicate(sha256: String) -> DuplicateStatus {
        guard !sha256.isEmpty else { return .notFound }
        let entry: FileEntry? = lock.withLock { model.fileByHash[sha256] }
        guard let entry else { return .notFound }

        if let bookmarkData = entry.bookmarkData {
            switch bookmarkChecker(bookmarkData) {
            case .exists(let resolvedName):
                return .existsConfirmed(source: entry.source, detail: resolvedName ?? entry.fileName)
            case .missing:
                removeFileRecord(sha256: sha256)
                return .notFound
            case .unknown:
                return .previouslyRecorded(source: entry.source, detail: entry.fileName)
            }
        }

        return .previouslyRecorded(source: entry.source, detail: entry.fileName)
    }

    // MARK: - 内部存储

    private func updateAlbumIdentifiers(sha256: String, liveIDs: [String]) {
        lock.withLock {
            guard var entry = model.albumByHash[sha256] else { return }
            entry.assetLocalIdentifiers = liveIDs
            entry.updatedAt = Date()
            model.albumByHash[sha256] = entry
            persistLocked()
        }
    }

    private func removeAlbumRecord(sha256: String) {
        lock.withLock {
            model.albumByHash.removeValue(forKey: sha256)
            persistLocked()
        }
    }

    private func removeFileRecord(sha256: String) {
        lock.withLock {
            model.fileByHash.removeValue(forKey: sha256)
            persistLocked()
        }
    }

    private func persistLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(model) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private static func loadModel(from url: URL) -> StoreModel {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(StoreModel.self, from: data) else {
            return StoreModel()
        }
        return decoded
    }

    private static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("EasyChat", isDirectory: true)
            .appendingPathComponent("export-ledger.json")
    }

    private static func defaultCheckBookmark(_ data: Data) -> BookmarkCheckResult {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return .unknown
        }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        guard secured || FileManager.default.isReadableFile(atPath: url.path) else {
            return .unknown
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
            return .exists(fileName: url.lastPathComponent)
        }
        return .missing
    }
}
