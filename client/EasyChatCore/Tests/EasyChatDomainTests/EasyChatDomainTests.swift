import EasyChatDomain
import XCTest

final class EasyChatDomainTests: XCTestCase {
    func testHardLimitsMatchSpec() {
        XCTAssertEqual(EasyChatLimits.maxVideoBytes, 200 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.maxNonVideoBytes, 50 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.chunkSizeBytes, 10 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.maxServerTTLSeconds, 48 * 60 * 60)
        XCTAssertEqual(EasyChatLimits.r2BucketName, "easychat")
        XCTAssertEqual(EasyChatLimits.libsignalVersion, "v0.110.0")
    }

    func testMediaQuotaBoundaries() throws {
        XCTAssertEqual(try validateMediaQuota(kind: .video, sizeBytes: 200 * 1024 * 1024), 20)
        XCTAssertEqual(try validateMediaQuota(kind: .document, sizeBytes: 50 * 1024 * 1024), 5)
        XCTAssertEqual(try validateMediaQuota(kind: .image, sizeBytes: 10 * 1024 * 1024 + 1), 2)
        XCTAssertEqual(try validateMediaQuota(kind: .audio, sizeBytes: 1), 1)

        XCTAssertThrowsError(try validateMediaQuota(kind: .video, sizeBytes: 200 * 1024 * 1024 + 1)) { err in
            XCTAssertEqual(
                err as? MediaQuotaError,
                .quotaExceeded(kind: .video, size: 200 * 1024 * 1024 + 1, maxAllowed: 200 * 1024 * 1024)
            )
        }
        XCTAssertThrowsError(try validateMediaQuota(kind: .document, sizeBytes: 50 * 1024 * 1024 + 1)) { err in
            XCTAssertEqual(
                err as? MediaQuotaError,
                .quotaExceeded(kind: .document, size: 50 * 1024 * 1024 + 1, maxAllowed: 50 * 1024 * 1024)
            )
        }
        XCTAssertThrowsError(try validateMediaQuota(kind: .image, sizeBytes: 0)) { err in
            XCTAssertEqual(err as? MediaQuotaError, .invalidSize(0))
        }
    }
}
