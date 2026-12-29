import Foundation
import XCTest

final class LocalExportLedgerTests: XCTestCase {
    private func makeTempStorageURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-ledger-test-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent("ledger.json"))
    }

    func testAlbumDuplicateConfirmedAndPersistedAcrossReload() {
        let (dir, file) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = LocalExportLedger(
            storageURL: file,
            albumChecker: { id in id == "ASSET-1" }
        )
        let hash = LocalExportLedger.sha256Hex(for: Data("video-payload".utf8))
        XCTAssertEqual(ledger.checkAlbumDuplicate(sha256: hash), .notFound)

        ledger.recordAlbumMedia(sha256: hash, assetLocalIdentifier: "ASSET-1", source: .sentFromAlbum)
        XCTAssertEqual(
            ledger.checkAlbumDuplicate(sha256: hash),
            .existsConfirmed(source: .sentFromAlbum, detail: nil)
        )

        // 重建实例验证磁盘持久化
        let reloaded = LocalExportLedger(
            storageURL: file,
            albumChecker: { id in id == "ASSET-1" }
        )
        XCTAssertEqual(
            reloaded.checkAlbumDuplicate(sha256: hash),
            .existsConfirmed(source: .sentFromAlbum, detail: nil)
        )
    }

    func testAlbumDeletedByUserAutoClearsRecordAndAllowsReSave() {
        let (dir, file) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = LockedBool(true)
        let ledger = LocalExportLedger(
            storageURL: file,
            albumChecker: { _ in state.value }
        )
        let hash = LocalExportLedger.sha256Hex(for: Data("photo-payload".utf8))
        ledger.recordAlbumMedia(sha256: hash, assetLocalIdentifier: "ASSET-2", source: .savedToAlbum)
        XCTAssertEqual(
            ledger.checkAlbumDuplicate(sha256: hash),
            .existsConfirmed(source: .savedToAlbum, detail: nil)
        )

        // 模拟用户在系统相册中手动删掉该资源
        state.value = false
        XCTAssertEqual(ledger.checkAlbumDuplicate(sha256: hash), .notFound)

        // 再次检查依然为空（旧失效记录已被清理）
        state.value = true
        XCTAssertEqual(ledger.checkAlbumDuplicate(sha256: hash), .notFound)
    }

    func testAlbumWithoutReadPermissionReturnsPreviouslyRecorded() {
        let (dir, file) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = LocalExportLedger(
            storageURL: file,
            albumChecker: { _ in nil }
        )
        let hash = LocalExportLedger.sha256Hex(for: Data("add-only".utf8))
        ledger.recordAlbumMedia(sha256: hash, assetLocalIdentifier: "ASSET-3", source: .savedToAlbum)
        XCTAssertEqual(
            ledger.checkAlbumDuplicate(sha256: hash),
            .previouslyRecorded(source: .savedToAlbum, detail: nil)
        )
    }

    func testFileBookmarkExistsMissingAndUnknownStates() {
        let (dir, file) = makeTempStorageURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let resultBox = LockedBookmarkResult(.exists(fileName: "report.pdf"))
        let ledger = LocalExportLedger(
            storageURL: file,
            albumChecker: { _ in nil },
            bookmarkChecker: { _ in resultBox.value }
        )
        let hash = LocalExportLedger.sha256Hex(for: Data("pdf-bytes".utf8))
        ledger.recordExportedFile(
            sha256: hash,
            fileName: "report.pdf",
            bookmarkData: Data([0x01, 0x02]),
            source: .exportedToFiles
        )

        XCTAssertEqual(
            ledger.checkFileDuplicate(sha256: hash),
            .existsConfirmed(source: .exportedToFiles, detail: "report.pdf")
        )

        resultBox.value = .unknown
        XCTAssertEqual(
            ledger.checkFileDuplicate(sha256: hash),
            .previouslyRecorded(source: .exportedToFiles, detail: "report.pdf")
        )

        resultBox.value = .missing
        XCTAssertEqual(ledger.checkFileDuplicate(sha256: hash), .notFound)
    }

    func testStreamingFileSHA256MatchesDataSHA256() throws {
        let (dir, _) = makeTempStorageURL()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<(700 * 1024)).map { UInt8($0 & 0xFF) })
        let sampleFile = dir.appendingPathComponent("sample.bin")
        try payload.write(to: sampleFile)

        XCTAssertEqual(
            try LocalExportLedger.sha256Hex(forFileURL: sampleFile),
            LocalExportLedger.sha256Hex(for: payload)
        )
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { self._value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

private final class LockedBookmarkResult: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: LocalExportLedger.BookmarkCheckResult
    init(_ value: LocalExportLedger.BookmarkCheckResult) { self._value = value }
    var value: LocalExportLedger.BookmarkCheckResult {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
