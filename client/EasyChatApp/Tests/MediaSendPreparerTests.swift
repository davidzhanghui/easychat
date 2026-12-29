import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class MediaSendPreparerTests: XCTestCase {
    func testSelectionStateOrdersRenumberAndRespectsLimit() {
        var selection = MediaSelectionState(maxCount: 3)
        XCTAssertTrue(selection.toggle("A"))
        XCTAssertTrue(selection.toggle("B"))
        XCTAssertTrue(selection.toggle("C"))
        XCTAssertFalse(selection.toggle("D"), "exceeding maxCount should return false")

        XCTAssertEqual(selection.orderIndex(for: "A"), 1)
        XCTAssertEqual(selection.orderIndex(for: "B"), 2)
        XCTAssertEqual(selection.orderIndex(for: "C"), 3)
        XCTAssertNil(selection.orderIndex(for: "D"))

        // 取消中间项 B 后，C 自动重排为 2，且可新增 D 为 3
        XCTAssertTrue(selection.toggle("B"))
        XCTAssertEqual(selection.orderIndex(for: "C"), 2)
        XCTAssertTrue(selection.toggle("D"))
        XCTAssertEqual(selection.orderIndex(for: "D"), 3)

        selection.prune(keeping: ["C"])
        XCTAssertEqual(selection.orderedIDs, ["C"])
    }

    func testPrepareImageOriginalPreservesExactBytesAndFormat() throws {
        let largePNG = try makeLargeTestPNG(width: 2400, height: 1800)
        let original = MediaSendPreparer.prepareImageData(
            rawData: largePNG,
            originalFileName: "photo.png",
            contentType: .png,
            sendOriginal: true
        )
        XCTAssertEqual(original.data, largePNG)
        XCTAssertEqual(original.fileName, "photo.png")
        XCTAssertEqual(original.mimeType, "image/png")

        let compressed = MediaSendPreparer.prepareImageData(
            rawData: largePNG,
            originalFileName: "photo.png",
            contentType: .png,
            sendOriginal: false
        )
        XCTAssertLessThan(compressed.data.count, largePNG.count)
        XCTAssertEqual(compressed.fileName, "photo.jpg")
        XCTAssertEqual(compressed.mimeType, "image/jpeg")

        // 验证长边已控制在 1600px 以内
        let source = try XCTUnwrap(CGImageSourceCreateWithData(compressed.data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let w = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let h = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(max(w, h), MediaSendPreparer.standardMaxPixelSize)
    }

    func testPrepareImageKeepsGIFUntouchedEvenWhenOriginalDisabled() {
        let fakeGIF = Data("GIF89a-dummy-payload".utf8)
        let prepared = MediaSendPreparer.prepareImageData(
            rawData: fakeGIF,
            originalFileName: "anim.gif",
            contentType: .gif,
            sendOriginal: false
        )
        XCTAssertEqual(prepared.data, fakeGIF)
        XCTAssertEqual(prepared.fileName, "anim.gif")
        XCTAssertEqual(prepared.mimeType, "image/gif")
    }

    func testFormatVideoDuration() {
        XCTAssertEqual(MediaSendPreparer.formatVideoDuration(0), "0:00")
        XCTAssertEqual(MediaSendPreparer.formatVideoDuration(18.2), "0:18")
        XCTAssertEqual(MediaSendPreparer.formatVideoDuration(65), "1:05")
        XCTAssertEqual(MediaSendPreparer.formatVideoDuration(3723), "1:02:03")
    }

    private func makeLargeTestPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let yf = Double(y) / Double(max(1, height - 1))
            for x in 0..<width {
                let xf = Double(x) / Double(max(1, width - 1))
                let idx = (y * width + x) * 4
                let wave = sin(xf * 14.0 + yf * 6.0) * 0.5 + 0.5
                let radial = cos((xf - 0.5) * 10.0) * cos((yf - 0.5) * 10.0) * 0.5 + 0.5
                pixels[idx] = UInt8(min(255, max(0, Int((xf * 0.6 + wave * 0.4) * 255))))
                pixels[idx + 1] = UInt8(min(255, max(0, Int((yf * 0.5 + radial * 0.5) * 255))))
                pixels[idx + 2] = UInt8(min(255, max(0, Int(((1.0 - xf) * 0.5 + wave * 0.5) * 255))))
                pixels[idx + 3] = 255
            }
        }
        let cgImage: CGImage = try pixels.withUnsafeMutableBytes { buf in
            let ctx = try XCTUnwrap(CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            return try XCTUnwrap(ctx.makeImage())
        }
        let output = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return output as Data
    }
}
