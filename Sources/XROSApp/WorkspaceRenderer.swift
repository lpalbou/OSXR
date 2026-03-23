import AppKit
import Metal
import MetalKit
import simd

private struct TexturedVertex {
    let position: SIMD2<Float>
    let uv: SIMD2<Float>
}

private struct ShaderUniforms {
    var mvp: simd_float4x4
}

@MainActor
private final class XRWorkspaceWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class WorkspaceRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice

    var captureCoordinator: ScreenCaptureCoordinator?

    private let sceneState: SceneState
    private let headPoseEstimator: HeadPoseEstimator
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let depthStencilState: MTLDepthStencilState
    private let vertexBuffer: MTLBuffer
    private let placeholderTexture: MTLTexture

    init(device: MTLDevice, sceneState: SceneState, headPoseEstimator: HeadPoseEstimator) throws {
        self.device = device
        self.sceneState = sceneState
        self.headPoseEstimator = headPoseEstimator

        guard let commandQueue = device.makeCommandQueue() else {
            throw NSError(domain: "xr-os.renderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal command queue."])
        }

        let shaderLibrary = try device.makeLibrary(source: Self.shaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = shaderLibrary.makeFunction(name: "vertex_main")
        descriptor.fragmentFunction = shaderLibrary.makeFunction(name: "fragment_main")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .depth32Float
        pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .lessEqual
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthStencilState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw NSError(domain: "xr-os.renderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal depth state."])
        }
        self.depthStencilState = depthStencilState
        self.commandQueue = commandQueue

        let quadVertices = [
            TexturedVertex(position: SIMD2<Float>(-0.5, -0.5), uv: SIMD2<Float>(0, 1)),
            TexturedVertex(position: SIMD2<Float>(0.5, -0.5), uv: SIMD2<Float>(1, 1)),
            TexturedVertex(position: SIMD2<Float>(-0.5, 0.5), uv: SIMD2<Float>(0, 0)),
            TexturedVertex(position: SIMD2<Float>(0.5, -0.5), uv: SIMD2<Float>(1, 1)),
            TexturedVertex(position: SIMD2<Float>(0.5, 0.5), uv: SIMD2<Float>(1, 0)),
            TexturedVertex(position: SIMD2<Float>(-0.5, 0.5), uv: SIMD2<Float>(0, 0)),
        ]

        guard let vertexBuffer = device.makeBuffer(
            bytes: quadVertices,
            length: MemoryLayout<TexturedVertex>.stride * quadVertices.count,
            options: []
        ) else {
            throw NSError(domain: "xr-os.renderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal vertex buffer."])
        }
        self.vertexBuffer = vertexBuffer
        placeholderTexture = Self.makePlaceholderTexture(device: device)

        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor)
        else {
            return
        }

        let pose = headPoseEstimator.currentPose
        let aspect = max(Float(view.drawableSize.width / max(view.drawableSize.height, 1)), 0.5)
        let projection = simd_float4x4.perspective(fovYRadians: Float(55).radians, aspect: aspect, near: 0.01, far: 100)
        let viewMatrix = pose.viewMatrix

        renderPassDescriptor.depthAttachment.texture = view.depthStencilTexture
        renderPassDescriptor.depthAttachment.loadAction = .clear
        renderPassDescriptor.depthAttachment.storeAction = .dontCare
        renderPassDescriptor.depthAttachment.clearDepth = 1

        encoder.setRenderPipelineState(pipelineState)
        encoder.setDepthStencilState(depthStencilState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)

        for monitor in sceneState.monitors {
            var uniforms = ShaderUniforms(mvp: projection * viewMatrix * monitor.modelMatrix)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 1)
            encoder.setFragmentTexture(captureCoordinator?.latestTexture(for: monitor.id) ?? placeholderTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private static func makePlaceholderTexture(device: MTLDevice) -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        let texture = device.makeTexture(descriptor: descriptor)!
        var pixel: [UInt8] = [30, 30, 36, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        return texture
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float2 position [[attribute(0)]];
        float2 uv [[attribute(1)]];
    };

    struct ShaderUniforms {
        float4x4 mvp;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut vertex_main(const device VertexIn* vertices [[buffer(0)]], constant ShaderUniforms& uniforms [[buffer(1)]], uint vertexID [[vertex_id]]) {
        VertexIn in = vertices[vertexID];
        VertexOut out;
        out.position = uniforms.mvp * float4(in.position, 0.0, 1.0);
        out.uv = in.uv;
        return out;
    }

    fragment float4 fragment_main(VertexOut in [[stage_in]], texture2d<float> colorTexture [[texture(0)]]) {
        constexpr sampler textureSampler(address::clamp_to_edge, filter::linear);
        return colorTexture.sample(textureSampler, in.uv);
    }
    """
}

@MainActor
final class WorkspaceWindowController {
    let window: NSWindow
    let renderer: WorkspaceRenderer

    private let overlayLabel = NSTextField(labelWithString: "")

    init(screen: NSScreen, sceneState: SceneState, headPoseEstimator: HeadPoseEstimator) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw NSError(domain: "xr-os.window", code: 1, userInfo: [NSLocalizedDescriptionKey: "Metal is unavailable on this Mac."])
        }

        renderer = try WorkspaceRenderer(device: device, sceneState: sceneState, headPoseEstimator: headPoseEstimator)

        let workspaceFrame = screen.frame
        let contentView = NSView(frame: workspaceFrame)
        let metalView = MTKView(frame: contentView.bounds, device: device)
        metalView.autoresizingMask = [.width, .height]
        metalView.preferredFramesPerSecond = 120
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.depthStencilPixelFormat = .depth32Float
        metalView.clearColor = MTLClearColorMake(0.02, 0.03, 0.05, 1)
        metalView.framebufferOnly = false
        metalView.delegate = renderer
        contentView.addSubview(metalView)

        overlayLabel.alignment = .center
        overlayLabel.textColor = .white
        overlayLabel.font = NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold)
        overlayLabel.frame = CGRect(x: 40, y: 40, width: workspaceFrame.width - 80, height: 44)
        overlayLabel.autoresizingMask = [.width, .minYMargin]
        overlayLabel.isHidden = true
        overlayLabel.wantsLayer = true
        overlayLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        overlayLabel.layer?.cornerRadius = 10
        contentView.addSubview(overlayLabel)

        window = XRWorkspaceWindow(
            contentRect: workspaceFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .transient, .ignoresCycle]
        window.backgroundColor = .black
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.isExcludedFromWindowsMenu = true
        window.contentView = contentView
    }

    func show() {
        window.orderFrontRegardless()
    }

    func setOverlayText(_ text: String?) {
        let resolved = text ?? ""
        overlayLabel.stringValue = resolved
        overlayLabel.isHidden = resolved.isEmpty
    }
}
