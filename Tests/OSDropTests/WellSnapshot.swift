import AppKit
import MetalKit
import XCTest
@testable import OSDrop

/// Render the production shader without opening a window or sampling the desktop.
@MainActor
struct WellSnapshot {
    private let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let queue: MTLCommandQueue
    private let output: MTLTexture
    private let readback: MTLBuffer
    private let pass = MTLRenderPassDescriptor()
    private let byteCount: Int
    let side: Int

    init(side: Int = 128) throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires a Metal device") }
        device = gpu
        self.side = side
        pipeline = try XCTUnwrap(MercuryWellView.pipeline(device: gpu, fromSource: true))
        queue = try XCTUnwrap(gpu.makeCommandQueue())
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false
        )
        // A shared buffer also works on Intel Macs without shared textures.
        desc.storageMode = .private
        desc.usage = .renderTarget
        output = try XCTUnwrap(gpu.makeTexture(descriptor: desc))
        byteCount = side * side * 4
        readback = try XCTUnwrap(gpu.makeBuffer(length: side * side * 4, options: .storageModeShared))
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
    }

    func draw(_ input: UInt8, _ uniforms: MercuryUniforms) throws -> Data {
        let image = WallpaperBitmap(bytes: Data([input, 0, 0, 255]), width: 1, height: 1, luma: 0.5)
        let texture = try XCTUnwrap(image.makeTexture(device: device))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        var values = uniforms
        encoder.setFragmentBytes(&values, length: MemoryLayout<MercuryUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.endEncoding()
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: side, height: side, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: side * 4, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        return Data(bytes: readback.contents(), count: byteCount)
    }

    func image(_ state: MercuryUniforms) throws -> CGImage {
        let provider = try XCTUnwrap(CGDataProvider(data: try draw(0, state) as CFData))
        return try XCTUnwrap(CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * side,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ))
    }
}
