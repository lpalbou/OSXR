import AppKit
import Metal
import MetalKit
import simd

private struct TexturedVertex {
    let position: SIMD2<Float>
    let uv: SIMD2<Float>
}

private struct ShaderUniforms {
    var viewProjectionMatrix: simd_float4x4
    var modelMatrix: simd_float4x4
    var surfaceParameters: SIMD4<Float>
}

@MainActor
private final class XRWorkspaceWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class WorkspaceRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice

    private let headPoseEstimator: HeadPoseEstimator
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let depthStencilState: MTLDepthStencilState
    private let vertexBuffer: MTLBuffer
    private let vertexCount: Int
    private let placeholderTexture: MTLTexture
    private let renderStateLock = NSLock()
    private var renderMonitors: [MonitorSurface] = []
    private var renderCaptureCoordinator: ScreenCaptureCoordinator?

    init(device: MTLDevice, sceneState: SceneState, headPoseEstimator: HeadPoseEstimator) throws {
        self.device = device
        self.headPoseEstimator = headPoseEstimator

        guard let commandQueue = device.makeCommandQueue() else {
            throw NSError(domain: "osxr.renderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal command queue."])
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
            throw NSError(domain: "osxr.renderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal depth state."])
        }
        self.depthStencilState = depthStencilState
        self.commandQueue = commandQueue

        let panelVertices = Self.makePanelMesh(horizontalSegments: 48, verticalSegments: 6)

        guard let vertexBuffer = device.makeBuffer(
            bytes: panelVertices,
            length: MemoryLayout<TexturedVertex>.stride * panelVertices.count,
            options: []
        ) else {
            throw NSError(domain: "osxr.renderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal vertex buffer."])
        }
        self.vertexBuffer = vertexBuffer
        self.vertexCount = panelVertices.count
        placeholderTexture = Self.makePlaceholderTexture(device: device)

        super.init()
        updateMonitors(sceneState.monitors)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func updateMonitors(_ monitors: [MonitorSurface]) {
        renderStateLock.lock()
        renderMonitors = monitors
        renderStateLock.unlock()
    }

    func setCaptureCoordinator(_ captureCoordinator: ScreenCaptureCoordinator?) {
        renderStateLock.lock()
        renderCaptureCoordinator = captureCoordinator
        renderStateLock.unlock()
    }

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
        let viewProjectionMatrix = projection * pose.viewMatrix

        renderPassDescriptor.depthAttachment.texture = view.depthStencilTexture
        renderPassDescriptor.depthAttachment.loadAction = .clear
        renderPassDescriptor.depthAttachment.storeAction = .dontCare
        renderPassDescriptor.depthAttachment.clearDepth = 1

        encoder.setRenderPipelineState(pipelineState)
        encoder.setDepthStencilState(depthStencilState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)

        let (monitors, captureCoordinator) = snapshotRenderState()
        for monitor in monitors {
            var uniforms = ShaderUniforms(
                viewProjectionMatrix: viewProjectionMatrix,
                modelMatrix: monitor.modelMatrix,
                surfaceParameters: SIMD4<Float>(monitor.widthMeters, monitor.heightMeters, monitor.curvatureDegrees.radians, 0)
            )
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 1)
            encoder.setFragmentTexture(captureCoordinator?.latestTexture(for: monitor.id) ?? placeholderTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func snapshotRenderState() -> ([MonitorSurface], ScreenCaptureCoordinator?) {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        return (renderMonitors, renderCaptureCoordinator)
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

    private static func makePanelMesh(horizontalSegments: Int, verticalSegments: Int) -> [TexturedVertex] {
        let resolvedHorizontalSegments = max(horizontalSegments, 1)
        let resolvedVerticalSegments = max(verticalSegments, 1)
        var vertices: [TexturedVertex] = []
        vertices.reserveCapacity(resolvedHorizontalSegments * resolvedVerticalSegments * 6)

        for verticalIndex in 0 ..< resolvedVerticalSegments {
            let v0 = Float(verticalIndex) / Float(resolvedVerticalSegments)
            let v1 = Float(verticalIndex + 1) / Float(resolvedVerticalSegments)
            let y0 = (0.5 - v0)
            let y1 = (0.5 - v1)

            for horizontalIndex in 0 ..< resolvedHorizontalSegments {
                let u0 = Float(horizontalIndex) / Float(resolvedHorizontalSegments)
                let u1 = Float(horizontalIndex + 1) / Float(resolvedHorizontalSegments)
                let x0 = u0 - 0.5
                let x1 = u1 - 0.5

                vertices.append(TexturedVertex(position: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(u0, v1)))
                vertices.append(TexturedVertex(position: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(u1, v1)))
                vertices.append(TexturedVertex(position: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(u0, v0)))

                vertices.append(TexturedVertex(position: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(u1, v1)))
                vertices.append(TexturedVertex(position: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(u1, v0)))
                vertices.append(TexturedVertex(position: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(u0, v0)))
            }
        }

        return vertices
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float2 position [[attribute(0)]];
        float2 uv [[attribute(1)]];
    };

    struct ShaderUniforms {
        float4x4 viewProjectionMatrix;
        float4x4 modelMatrix;
        float4 surfaceParameters;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut vertex_main(const device VertexIn* vertices [[buffer(0)]], constant ShaderUniforms& uniforms [[buffer(1)]], uint vertexID [[vertex_id]]) {
        VertexIn in = vertices[vertexID];
        VertexOut out;
        float widthMeters = uniforms.surfaceParameters.x;
        float heightMeters = uniforms.surfaceParameters.y;
        float curvatureRadians = uniforms.surfaceParameters.z;

        float3 localPosition;
        if (fabs(curvatureRadians) > 0.0001) {
            float theta = in.position.x * curvatureRadians;
            float radius = widthMeters / max(fabs(curvatureRadians), 0.0001);
            localPosition = float3(
                sin(theta) * radius,
                in.position.y * heightMeters,
                (1.0 - cos(theta)) * radius
            );
        } else {
            localPosition = float3(in.position.x * widthMeters, in.position.y * heightMeters, 0.0);
        }

        out.position = uniforms.viewProjectionMatrix * uniforms.modelMatrix * float4(localPosition, 1.0);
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
    enum OverlayStyle {
        case standard
        case calibration
    }

    let window: NSWindow
    let renderer: WorkspaceRenderer

    private let overlayBackdropView = NSVisualEffectView(frame: .zero)
    private let overlayCardView = NSVisualEffectView(frame: .zero)
    private let overlayLabel = NSTextField(labelWithString: "")

    init(screen: NSScreen, sceneState: SceneState, headPoseEstimator: HeadPoseEstimator) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw NSError(domain: "osxr.window", code: 1, userInfo: [NSLocalizedDescriptionKey: "Metal is unavailable on this Mac."])
        }

        renderer = try WorkspaceRenderer(device: device, sceneState: sceneState, headPoseEstimator: headPoseEstimator)

        let workspaceFrame = screen.frame
        let contentView = NSView(frame: CGRect(origin: .zero, size: workspaceFrame.size))
        let metalView = MTKView(frame: contentView.bounds, device: device)
        metalView.autoresizingMask = [.width, .height]
        metalView.preferredFramesPerSecond = 120
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.depthStencilPixelFormat = .depth32Float
        metalView.clearColor = MTLClearColorMake(0.02, 0.03, 0.05, 1)
        metalView.framebufferOnly = false
        metalView.delegate = renderer
        contentView.addSubview(metalView)

        overlayBackdropView.frame = contentView.bounds
        overlayBackdropView.autoresizingMask = [.width, .height]
        overlayBackdropView.material = .hudWindow
        overlayBackdropView.state = .active
        overlayBackdropView.blendingMode = .behindWindow
        overlayBackdropView.wantsLayer = true
        overlayBackdropView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        overlayBackdropView.isHidden = true
        contentView.addSubview(overlayBackdropView)

        overlayCardView.frame = CGRect(
            x: max((workspaceFrame.width - 720) * 0.5, 40),
            y: max((workspaceFrame.height - 180) * 0.5, 80),
            width: min(720, workspaceFrame.width - 80),
            height: 180
        )
        overlayCardView.autoresizingMask = [
            .minXMargin, .maxXMargin, .minYMargin, .maxYMargin,
        ]
        overlayCardView.material = .hudWindow
        overlayCardView.state = .active
        overlayCardView.blendingMode = .withinWindow
        overlayCardView.wantsLayer = true
        overlayCardView.layer?.cornerRadius = 24
        overlayCardView.layer?.borderWidth = 1
        overlayCardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        overlayCardView.isHidden = true
        contentView.addSubview(overlayCardView)

        overlayLabel.alignment = .center
        overlayLabel.textColor = .white
        overlayLabel.font = NSFont.monospacedSystemFont(ofSize: 28, weight: .semibold)
        overlayLabel.frame = CGRect(
            x: 36,
            y: 40,
            width: overlayCardView.frame.width - 72,
            height: overlayCardView.frame.height - 80
        )
        overlayLabel.autoresizingMask = [.width, .height]
        overlayLabel.lineBreakMode = .byWordWrapping
        overlayLabel.maximumNumberOfLines = 0
        overlayLabel.cell?.wraps = true
        overlayLabel.cell?.usesSingleLineMode = false
        overlayLabel.isHidden = true
        overlayCardView.addSubview(overlayLabel)

        // When passing a specific `screen:`, the `contentRect` origin is interpreted in that
        // screen's coordinate space (not global display coordinates). Use (0,0) here and then
        // explicitly set the global frame.
        window = XRWorkspaceWindow(
            contentRect: CGRect(origin: .zero, size: workspaceFrame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(workspaceFrame, display: true)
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

    func setOverlayText(_ text: String?, style: OverlayStyle = .standard) {
        let resolved = text ?? ""
        overlayLabel.stringValue = resolved
        let isVisible = !resolved.isEmpty
        overlayLabel.isHidden = !isVisible
        overlayCardView.isHidden = !isVisible
        overlayBackdropView.isHidden = !isVisible || style != .calibration

        switch style {
        case .standard:
            overlayCardView.material = .menu
            overlayCardView.frame.size.height = 120
            overlayCardView.frame.origin = CGPoint(
                x: max((window.frame.width - overlayCardView.frame.width) * 0.5, 40),
                y: max((window.frame.height * 0.18), 60)
            )
            overlayLabel.font = NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold)
            overlayBackdropView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.08).cgColor
        case .calibration:
            overlayCardView.material = .hudWindow
            overlayCardView.frame.size.height = 180
            overlayCardView.frame.origin = CGPoint(
                x: max((window.frame.width - overlayCardView.frame.width) * 0.5, 40),
                y: max((window.frame.height - overlayCardView.frame.height) * 0.5, 80)
            )
            overlayLabel.font = NSFont.monospacedSystemFont(ofSize: 28, weight: .semibold)
            overlayBackdropView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        }

        overlayLabel.frame = CGRect(
            x: 36,
            y: 40,
            width: overlayCardView.frame.width - 72,
            height: overlayCardView.frame.height - 80
        )
    }
}
