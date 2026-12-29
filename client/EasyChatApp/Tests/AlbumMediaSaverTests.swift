import Foundation
import Photos
import XCTest

final class AlbumMediaSaverTests: XCTestCase {
    @MainActor
    func testSaveVideoFromMainActorExecutesChangeBlockOnBackgroundQueueWithoutTrapping() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-saver-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mp4URL = dir.appendingPathComponent("6.mp4")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: mp4URL)

        let bgQueue = DispatchQueue(label: "com.easychat.test.photos.serial")
        let box = LockedResult()

        let createdID = try await AlbumMediaSaver.save(
            .video(fileURL: mp4URL, fileName: "6.mp4", mimeType: "video/mp4"),
            executeChanges: { changeBlock in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    bgQueue.async {
                        // 模拟 PHPhotoLibrary 在后台串行队列调用 changeBlock
                        box.ranOnMainThread = Thread.isMainThread
                        changeBlock()
                        continuation.resume()
                    }
                }
            },
            writeResource: { spec in
                box.spec = spec
                return "ASSET-VIDEO-1"
            }
        )

        XCTAssertEqual(createdID, "ASSET-VIDEO-1")
        XCTAssertEqual(box.ranOnMainThread, false)
        XCTAssertEqual(box.spec?.resourceType, .video)
        XCTAssertEqual(box.spec?.payload, .videoFile(mp4URL, shouldMoveFile: false))
        XCTAssertEqual(box.spec?.originalFilename, "6.mp4")
    }

    func testSaveVideoWithoutFileExtensionCreatesTypedTempCopyAndCleansUpAfterSave() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-saver-noext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawURL = dir.appendingPathComponent("blob_abc123")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: rawURL)

        let box = LockedResult()

        try await AlbumMediaSaver.save(
            .video(fileURL: rawURL, fileName: "clip", mimeType: "video/quicktime"),
            executeChanges: { changeBlock in
                changeBlock()
            },
            writeResource: { spec in
                box.spec = spec
                if case .videoFile(let tempURL, _) = spec.payload {
                    box.fileExistedDuringSave = FileManager.default.fileExists(atPath: tempURL.path)
                }
                return "ASSET-VIDEO-2"
            }
        )

        XCTAssertEqual(box.fileExistedDuringSave, true)
        guard case .videoFile(let savedURL, let shouldMove)? = box.spec?.payload else {
            return XCTFail("expected videoFile payload")
        }
        XCTAssertFalse(shouldMove)
        XCTAssertEqual(savedURL.pathExtension.lowercased(), "mov")
        XCTAssertEqual(box.spec?.originalFilename, "clip.mov")
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedURL.path), "temporary video copy should be cleaned up")
    }

    func testSaveVideoCleansUpTempCopyEvenWhenPhotosThrows() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-saver-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawURL = dir.appendingPathComponent("blob_err")
        try Data([0x01, 0x02]).write(to: rawURL)

        struct DummyError: Error {}
        let box = LockedResult()

        do {
            try await AlbumMediaSaver.save(
                .video(fileURL: rawURL, fileName: nil, mimeType: nil),
                executeChanges: { changeBlock in
                    changeBlock()
                    throw DummyError()
                },
                writeResource: { spec in
                    box.spec = spec
                    return nil
                }
            )
            XCTFail("expected DummyError")
        } catch is DummyError {
            // expected
        }

        guard case .videoFile(let savedURL, _)? = box.spec?.payload else {
            return XCTFail("expected videoFile payload")
        }
        XCTAssertEqual(savedURL.pathExtension.lowercased(), "mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedURL.path))
    }

    @MainActor
    func testSavePhotoFromMainActorUsesPhotoDataAndOriginalFilename() async throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
        let bgQueue = DispatchQueue(label: "com.easychat.test.photos.photo")
        let box = LockedResult()

        let createdID = try await AlbumMediaSaver.save(
            .photo(data: pngBytes, fileName: "shot.png"),
            executeChanges: { changeBlock in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    bgQueue.async {
                        box.ranOnMainThread = Thread.isMainThread
                        changeBlock()
                        continuation.resume()
                    }
                }
            },
            writeResource: { spec in
                box.spec = spec
                return "ASSET-PHOTO-1"
            }
        )

        XCTAssertEqual(createdID, "ASSET-PHOTO-1")
        XCTAssertEqual(box.ranOnMainThread, false)
        XCTAssertEqual(box.spec?.resourceType, .photo)
        XCTAssertEqual(box.spec?.payload, .photoData(pngBytes))
        XCTAssertEqual(box.spec?.originalFilename, "shot.png")
    }
}

private final class LockedResult: @unchecked Sendable {
    private let lock = NSLock()
    private var _ranOnMainThread: Bool?
    private var _spec: AlbumMediaSaver.ResourceSpec?
    private var _fileExistedDuringSave: Bool?

    var ranOnMainThread: Bool? {
        get { lock.withLock { _ranOnMainThread } }
        set { lock.withLock { _ranOnMainThread = newValue } }
    }

    var spec: AlbumMediaSaver.ResourceSpec? {
        get { lock.withLock { _spec } }
        set { lock.withLock { _spec = newValue } }
    }

    var fileExistedDuringSave: Bool? {
        get { lock.withLock { _fileExistedDuringSave } }
        set { lock.withLock { _fileExistedDuringSave = newValue } }
    }
}
