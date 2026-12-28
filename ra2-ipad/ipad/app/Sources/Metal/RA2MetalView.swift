import MetalKit
import UIKit

private struct RA2ViewportUniforms {
    var fitRect: SIMD4<Float>
    var zoomPan: SIMD4<Float>
}

/// MTKView subclass that uploads BGRA8888 frames published by ra2_hal_video
/// and presents them with aspect-fit letterboxing + pinch-zoom/pan.
final class RA2MetalView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var gameTexture: MTLTexture?
    private var lastFrameSeq: UInt64 = 0

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device ?? MTLCreateSystemDefaultDevice())
        commonInit()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        self.device = MTLCreateSystemDefaultDevice()
        commonInit()
    }

    private func commonInit() {
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        preferredFramesPerSecond = 60
        isPaused = false
        enableSetNeedsDisplay = false
        delegate = self

        guard let dev = device else { return }
        commandQueue = dev.makeCommandQueue()
        buildPipeline(device: dev)
    }

    private func buildPipeline(device: MTLDevice) {
        guard let library = device.makeDefaultLibrary(),
              let vfn = library.makeFunction(name: "ra2FullscreenVertex"),
              let ffn = library.makeFunction(name: "ra2FramebufferFragment") else {
            return
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = colorPixelFormat
        pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncViewportBounds()
    }

    func syncViewportBounds() {
        var vp = ra2_viewport_t()
        ra2_video_get_viewport(&vp)
        vp.screen_width = Float(max(bounds.width, 1))
        vp.screen_height = Float(max(bounds.height, 1))
        ra2_video_set_viewport(&vp)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        syncViewportBounds()
    }

    func draw(in view: MTKView) {
        ra2_hal_tick()

        guard let dev = device,
              let queue = commandQueue,
              let pipeline = pipelineState,
              let passDesc = currentRenderPassDescriptor,
              let drawable = currentDrawable else {
            return
        }

        var frame = ra2_frame_view_t()
        if ra2_video_acquire_frame(&frame) {
            defer { ra2_video_release_frame() }
            if let pixels = frame.bgra_pixels, frame.width > 0, frame.height > 0 {
                let w = Int(frame.width)
                let h = Int(frame.height)
                if gameTexture == nil || gameTexture?.width != w || gameTexture?.height != h {
                    let td = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .bgra8Unorm,
                        width: w,
                        height: h,
                        mipmapped: false
                    )
                    td.usage = [.shaderRead]
                    gameTexture = dev.makeTexture(descriptor: td)
                    lastFrameSeq = 0
                }
                if frame.frame_seq != lastFrameSeq, let tex = gameTexture {
                    let region = MTLRegionMake2D(0, 0, w, h)
                    tex.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: Int(frame.pitch))
                    lastFrameSeq = frame.frame_seq
                }
            }
        }

        guard let tex = gameTexture,
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        var fx: Float = 0, fy: Float = 0, fw: Float = 1, fh: Float = 1
        ra2_video_get_aspect_fit_norm(&fx, &fy, &fw, &fh)
        var vp = ra2_viewport_t()
        ra2_video_get_viewport(&vp)
        var uniforms = RA2ViewportUniforms(
            fitRect: SIMD4<Float>(fx, fy, fw, fh),
            zoomPan: SIMD4<Float>(vp.zoom, vp.pan_x, vp.pan_y, 0)
        )

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(tex, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<RA2ViewportUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
