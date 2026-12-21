import AppKit
import ImageIO
import Metal
import XCTest
@testable import OSDrop
import OSDropCore

final class WallpaperTests: XCTestCase {
    private func imageFile(frames: Int = 1) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("OSDrop-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let type = frames == 1 ? "public.png" : "com.compuserve.gif"
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, frames, nil))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 80, bitsPerComponent: 8, bytesPerRow: 640,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 80))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 80, y: 40, width: 80, height: 40))
        let image = try XCTUnwrap(context.makeImage())
        for _ in 0..<frames { CGImageDestinationAddImage(destination, image, nil) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testRetinaCropRespectsDisplayOriginAndFileChanges() async throws {
        let loader = WallpaperLoader()
        let url = try imageFile()
        let source = WallpaperSource(url: url, scaling: .fill)
        let screen = CGRect(x: -160, y: 500, width: 160, height: 80)
        func request(_ corner: DropCorner) -> WallpaperRequest {
            WallpaperRequest(source: source, screenFrame: screen,
                             windowFrame: corner.windowFrame(size: 24, inset: 0, in: screen), backingScale: 2)
        }
        for corner in DropCorner.allCases {
            let result = await loader.load(request(corner))
            let crop = try XCTUnwrap(result)
            XCTAssertEqual(crop.width, 48)
            XCTAssertEqual(crop.height, 48)
            XCTAssertEqual(crop.bytes.count, 48 * 48 * 4)
            XCTAssertEqual(crop.luma, corner == .topRight ? 0.299 : 0.114, accuracy: 0.01)
        }
        let cached = await loader.load(request(.bottomRight))
        XCTAssertNotNil(cached)
        try Data("corrupt".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
        let changed = await loader.load(request(.bottomRight))
        XCTAssertNil(changed)
    }

    func testScalingAndLetterboxColorAffectTheSameWell() async throws {
        let loader = WallpaperLoader()
        let url = try imageFile()
        let screen = CGRect(x: -100, y: 50, width: 100, height: 160)
        let frame = DropCorner.topRight.windowFrame(size: 20, inset: 0, in: screen)
        func request(_ scaling: WallpaperSource.Scaling, fill: SIMD3<Float>? = nil) -> WallpaperRequest {
            WallpaperRequest(source: WallpaperSource(url: url, scaling: scaling, fillColor: fill),
                             screenFrame: screen, windowFrame: frame, backingScale: 1)
        }
        let size = CGSize(width: 160, height: 80)
        XCTAssertEqual(request(.fill).source.imageRect(size: size, in: screen),
                       CGRect(x: -210, y: 50, width: 320, height: 160))
        XCTAssertEqual(request(.fit).source.imageRect(size: size, in: screen),
                       CGRect(x: -100, y: 105, width: 100, height: 50))
        XCTAssertEqual(request(.stretch).source.imageRect(size: size, in: screen), screen)
        let unknown = await loader.load(request(.fit))
        XCTAssertNil(unknown, "An unknown letterbox color must fall back to Glass")
        let fit = await loader.load(request(.fit, fill: SIMD3(0, 1, 0)))
        XCTAssertEqual(try XCTUnwrap(fit).luma, 0.587, accuracy: 0.01)
        let stretch = await loader.load(request(.stretch))
        XCTAssertEqual(try XCTUnwrap(stretch).luma, 0.299, accuracy: 0.01)
    }

    func testMissingAndAnimatedWallpaperDoNotProduceTextures() async throws {
        let loader = WallpaperLoader()
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let animated = try imageFile(frames: 2)
        let missing = animated.appendingPathExtension("missing")
        for url in [missing, animated] {
            let request = WallpaperRequest(source: WallpaperSource(url: url, scaling: .fill),
                                           screenFrame: frame, windowFrame: frame, backingScale: 1)
            let result = await loader.load(request)
            XCTAssertNil(result)
        }
    }

    func testSystemWallpaperSymlinkTracksTheTarget() async throws {
        let loader = WallpaperLoader()
        let target = try imageFile()
        let link = target.appendingPathExtension("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: link) }
        let screen = CGRect(x: 0, y: 0, width: 160, height: 80)
        let request = WallpaperRequest(source: WallpaperSource(url: link, scaling: .fill),
                                       screenFrame: screen, windowFrame: screen, backingScale: 1)
        let first = await loader.load(request)
        XCTAssertNotNil(first)
        try FileManager.default.removeItem(at: target)
        let afterRemoval = await loader.load(request)
        XCTAssertNil(afterRemoval)
    }
}
